defmodule GrpcConnectionPool.StrategyTest do
  use ExUnit.Case, async: true

  alias GrpcConnectionPool.Strategy

  alias GrpcConnectionPool.Strategy.{
    ConsistentHash,
    LeastInFlight,
    PeakEwma,
    PowerOfTwo,
    Random,
    RoundRobin,
    SchedulerAffinity,
    ShardedRoundRobin
  }

  describe "Strategy.resolve/1" do
    test "resolves all built-in strategy atoms" do
      assert Strategy.resolve(:round_robin) == RoundRobin
      assert Strategy.resolve(:sharded_round_robin) == ShardedRoundRobin
      assert Strategy.resolve(:random) == Random
      assert Strategy.resolve(:power_of_two) == PowerOfTwo
      assert Strategy.resolve(:least_in_flight) == LeastInFlight
      assert Strategy.resolve(:peak_ewma) == PeakEwma
      assert Strategy.resolve(:scheduler_affinity) == SchedulerAffinity
      assert Strategy.resolve(:consistent_hash) == ConsistentHash
    end

    test "passes through custom module" do
      assert Strategy.resolve(MyApp.CustomStrategy) == MyApp.CustomStrategy
    end
  end

  describe "RoundRobin" do
    test "init returns an atomics ref" do
      state = RoundRobin.init(:test_pool, 10)
      assert is_reference(state)
    end

    test "select returns sequential indices that wrap around" do
      state = RoundRobin.init(:test_pool, 10)

      indices =
        for _ <- 1..20 do
          {:ok, idx} = RoundRobin.select(state, 5, :unused)
          idx
        end

      assert length(Enum.uniq(indices)) == 5
      assert Enum.all?(indices, &(&1 >= 0 and &1 < 5))

      pairs = Enum.zip(indices, tl(indices))
      assert Enum.all?(pairs, fn {a, b} -> rem(b - a + 5, 5) == 1 or (a == 4 and b == 0) end)
    end
  end

  describe "ShardedRoundRobin" do
    test "distributes indices across all channels" do
      state = ShardedRoundRobin.init(:test_pool, 5)

      indices =
        for _ <- 1..50 do
          {:ok, idx} = ShardedRoundRobin.select(state, 5, :unused)
          idx
        end

      assert Enum.all?(indices, &(&1 >= 0 and &1 < 5))
      assert length(Enum.uniq(indices)) == 5
    end
  end

  describe "Random" do
    test "init returns :ok" do
      assert Random.init(:test_pool, 10) == :ok
    end

    test "select returns valid indices" do
      state = Random.init(:test_pool, 10)

      for _ <- 1..100 do
        {:ok, idx} = Random.select(state, 10, :unused)
        assert idx >= 0 and idx < 10
      end
    end

    test "select with channel_count=1 always returns 0" do
      state = Random.init(:test_pool, 1)

      for _ <- 1..10 do
        assert {:ok, 0} = Random.select(state, 1, :unused)
      end
    end
  end

  describe "PowerOfTwo" do
    @ets :unused

    test "init returns a cache-line-padded atomics ref sized to at least pool_size" do
      assert {ref, size} = PowerOfTwo.init(:test_pool, 10)
      assert is_reference(ref)
      assert size >= 10
    end

    test "select returns valid indices" do
      state = PowerOfTwo.init(:test_pool, 10)

      for _ <- 1..100 do
        {:ok, idx} = PowerOfTwo.select(state, 10, @ets)
        assert idx >= 0 and idx < 10
      end
    end

    test "select with channel_count=1 returns 0" do
      state = PowerOfTwo.init(:test_pool, 1)
      assert {:ok, 0} = PowerOfTwo.select(state, 1, @ets)
    end

    test "select increments the chosen slot's padded counter" do
      state = PowerOfTwo.init(:test_pool, 10)

      total_before = Enum.sum(for slot <- 0..9, do: PowerOfTwo.slot_count(state, slot))
      assert total_before == 0

      for _ <- 1..100, do: PowerOfTwo.select(state, 10, @ets)

      total_after = Enum.sum(for slot <- 0..9, do: PowerOfTwo.slot_count(state, slot))
      assert total_after == 100
    end

    test "lifecycle hooks seed new slots and preserve counters on compaction" do
      state = PowerOfTwo.init(:test_pool, 4)

      for _ <- 1..40, do: PowerOfTwo.select(state, 2, @ets)

      min_existing = min(PowerOfTwo.slot_count(state, 0), PowerOfTwo.slot_count(state, 1))
      assert min_existing > 0

      :ok = PowerOfTwo.on_slot_added(state, 2)
      assert PowerOfTwo.slot_count(state, 2) == min_existing

      slot2_val = PowerOfTwo.slot_count(state, 2)
      :ok = PowerOfTwo.on_slot_moved(state, 2, 0)
      assert PowerOfTwo.slot_count(state, 0) == slot2_val
      assert PowerOfTwo.slot_count(state, 2) == 0
    end

    test "stays valid (no crash) when channel_count exceeds the counter array" do
      Application.put_env(:grpc_connection_pool, :power_of_two_max_slots, 2)
      on_exit(fn -> Application.delete_env(:grpc_connection_pool, :power_of_two_max_slots) end)

      {_ref, size} = state = PowerOfTwo.init(:test_pool, 1)
      assert size == 2

      for _ <- 1..100 do
        {:ok, idx} = PowerOfTwo.select(state, 10, @ets)
        assert idx >= 0 and idx < 10
      end
    end
  end

  describe "LeastInFlight" do
    test "prefers the channel with fewer active in-flight streams" do
      in_flight = :atomics.new(2 * Strategy.cache_line_words(), signed: false)
      latency = :atomics.new(2 * Strategy.cache_line_words(), signed: false)

      :atomics.put(in_flight, Strategy.padded_index(0), 50)
      :atomics.put(in_flight, Strategy.padded_index(1), 0)

      ctx = %{ets_table: :unused, in_flight: in_flight, latency: latency, max_slots: 2, key: nil}

      for _ <- 1..20 do
        assert {:ok, 1} = LeastInFlight.select_with_context(:ok, 2, ctx)
      end
    end
  end

  describe "PeakEwma" do
    test "prefers the channel with lower latency * (in_flight + 1)" do
      in_flight = :atomics.new(2 * Strategy.cache_line_words(), signed: false)
      latency = :atomics.new(2 * Strategy.cache_line_words(), signed: false)

      # Slot 0 is slow (50ms), Slot 1 is fast (1ms) with equal in-flight.
      :atomics.put(latency, Strategy.padded_index(0), 50_000)
      :atomics.put(latency, Strategy.padded_index(1), 1_000)

      ctx = %{ets_table: :unused, in_flight: in_flight, latency: latency, max_slots: 2, key: nil}

      for _ <- 1..20 do
        assert {:ok, 1} = PeakEwma.select_with_context(:ok, 2, ctx)
      end
    end
  end

  describe "SchedulerAffinity" do
    test "returns deterministic valid index for the current scheduler" do
      state = SchedulerAffinity.init(:test_pool, 4)

      for _ <- 1..20 do
        {:ok, idx} = SchedulerAffinity.select(state, 4, :unused)
        assert idx >= 0 and idx < 4
      end
    end
  end

  describe "ConsistentHash" do
    test "deterministically maps the same key to the same bucket" do
      ctx = %{ets_table: :unused, in_flight: nil, latency: nil, max_slots: 10, key: "tenant-42"}

      {:ok, first} = ConsistentHash.select_with_context(:ok, 10, ctx)

      for _ <- 1..20 do
        assert {:ok, ^first} = ConsistentHash.select_with_context(:ok, 10, ctx)
      end
    end

    test "distributes keys across buckets with minimal remapping on resize" do
      buckets_10 = for i <- 1..1000, do: ConsistentHash.jump_hash("key-#{i}", 10)
      buckets_11 = for i <- 1..1000, do: ConsistentHash.jump_hash("key-#{i}", 11)

      # All 10 buckets used
      assert length(Enum.uniq(buckets_10)) == 10

      # Jump Consistent Hash moves roughly 1/11 (~9%) of keys when growing 10 -> 11
      moved =
        Enum.zip(buckets_10, buckets_11)
        |> Enum.count(fn {a, b} -> a != b end)

      assert moved > 40 and moved < 180
    end
  end
end
