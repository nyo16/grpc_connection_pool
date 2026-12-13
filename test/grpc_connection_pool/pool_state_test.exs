defmodule GrpcConnectionPool.PoolStateTest do
  @moduledoc """
  Exercises the serialized slot lifecycle, worker monitoring, hole-free
  compaction, credential stripping, and `:persistent_term` backend in `PoolState`.
  """
  use ExUnit.Case, async: false

  alias GrpcConnectionPool.PoolState

  setup do
    pool_name = :"PoolStateTest.#{:erlang.unique_integer([:positive])}"
    {:ok, config} = GrpcConnectionPool.Config.local(pool_size: 1, pool_name: pool_name)

    {:ok, _pid} = start_supervised({PoolState, pool_name: pool_name, config: config})

    %{pool_name: pool_name, ets_table: :"#{pool_name}.ETS"}
  end

  defp channel_count(ets_table) do
    case :ets.lookup(ets_table, :channel_count) do
      [{:channel_count, c}] -> c
      [] -> 0
    end
  end

  defp populated_slots(ets_table) do
    :ets.tab2list(ets_table)
    |> Enum.flat_map(fn
      {idx, _channel} when is_integer(idx) -> [idx]
      _ -> []
    end)
    |> Enum.sort()
  end

  defp assert_consistent(ets_table) do
    count = channel_count(ets_table)
    slots = populated_slots(ets_table)

    assert slots == Enum.to_list(0..(count - 1)//1),
           "expected contiguous slots 0..#{count - 1}, got #{inspect(slots)} (count=#{count})"

    count
  end

  test "concurrent registration yields contiguous slots with no gaps or duplicates", %{
    pool_name: pool_name,
    ets_table: ets_table
  } do
    n = 25
    pids = for _ <- 1..n, do: spawn(fn -> Process.sleep(:infinity) end)

    on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)

    slots =
      pids
      |> Enum.with_index()
      |> Task.async_stream(
        fn {pid, i} ->
          {:ok, slot} = PoolState.register_channel(pool_name, pid, {:mock_channel, i})
          slot
        end,
        max_concurrency: n,
        ordered: false
      )
      |> Enum.map(fn {:ok, slot} -> slot end)
      |> Enum.sort()

    assert slots == Enum.to_list(0..(n - 1))
    assert channel_count(ets_table) == n
    assert assert_consistent(ets_table) == n
  end

  test "register is idempotent per pid (no double count on re-register)", %{
    pool_name: pool_name,
    ets_table: ets_table
  } do
    {:ok, slot1} = PoolState.register_channel(pool_name, self(), :chan_a)
    {:ok, slot2} = PoolState.register_channel(pool_name, self(), :chan_b)

    assert slot1 == slot2
    assert channel_count(ets_table) == 1
    assert [{^slot1, :chan_b}] = :ets.lookup(ets_table, slot1)
  end

  test "strips credentials from GRPC.Channel before storing in ETS", %{
    pool_name: pool_name,
    ets_table: ets_table
  } do
    channel = %GRPC.Channel{
      host: "api.example.com",
      port: 443,
      scheme: "https",
      cred: %GRPC.Credential{ssl: [verify: :verify_peer, cacerts: ["big_cert_bundle"]]}
    }

    {:ok, slot} = PoolState.register_channel(pool_name, self(), channel)

    assert [{^slot, %GRPC.Channel{cred: nil, host: "api.example.com"}}] =
             :ets.lookup(ets_table, slot)
  end

  test "releasing a middle slot compacts the array and keeps count correct", %{
    pool_name: pool_name,
    ets_table: ets_table
  } do
    pids = for _ <- 1..5, do: spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)

    for {pid, i} <- Enum.with_index(pids) do
      {:ok, _} = PoolState.register_channel(pool_name, pid, {:mock_channel, i})
    end

    assert assert_consistent(ets_table) == 5

    middle_pid = Enum.at(pids, 1)
    :ok = PoolState.unregister_channel(pool_name, middle_pid)
    assert assert_consistent(ets_table) == 4

    # Releasing an already-released pid is a no-op.
    :ok = PoolState.unregister_channel(pool_name, middle_pid)
    assert assert_consistent(ets_table) == 4
  end

  test "brutally killed worker is automatically unregistered via monitor", %{
    pool_name: pool_name,
    ets_table: ets_table
  } do
    pids = for _ <- 1..3, do: spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)

    for {pid, i} <- Enum.with_index(pids) do
      {:ok, _} = PoolState.register_channel(pool_name, pid, {:mock_channel, i})
    end

    assert assert_consistent(ets_table) == 3

    # Kill middle worker without calling unregister_channel.
    Process.exit(Enum.at(pids, 1), :kill)

    assert GrpcConnectionPool.TestServer.wait_until(
             fn -> channel_count(ets_table) == 2 end,
             1_000
           )

    assert assert_consistent(ets_table) == 2
  end

  test "interleaved concurrent register/unregister stays consistent", %{
    pool_name: pool_name,
    ets_table: ets_table
  } do
    pids = for _ <- 1..20, do: spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)

    for {pid, i} <- Enum.with_index(pids) do
      {:ok, _} = PoolState.register_channel(pool_name, pid, {:mock_channel, i})
    end

    assert assert_consistent(ets_table) == 20

    {to_release, _keep} = Enum.split(pids, 10)

    to_release
    |> Task.async_stream(fn pid -> PoolState.unregister_channel(pool_name, pid) end,
      max_concurrency: 10,
      ordered: false
    )
    |> Stream.run()

    assert assert_consistent(ets_table) == 10
  end

  test "await_ready wakes up immediately upon first channel registration", %{pool_name: pool_name} do
    parent = self()

    task =
      Task.async(fn ->
        t0 = System.monotonic_time(:millisecond)
        res = PoolState.await_ready(pool_name, 5_000)
        send(parent, {:woke_up, res, System.monotonic_time(:millisecond) - t0})
      end)

    Process.sleep(30)
    {:ok, _} = PoolState.register_channel(pool_name, self(), :chan_ready)

    Task.await(task, 2_000)
    assert_receive {:woke_up, :ok, elapsed_ms}
    assert elapsed_ms < 500
  end

  test "persistent_term entries are erased on GenServer shutdown" do
    pool_name = :"PoolStateCleanup.#{:erlang.unique_integer([:positive])}"

    {:ok, config} =
      GrpcConnectionPool.Config.local(
        pool_size: 1,
        pool_name: pool_name,
        storage: :persistent_term
      )

    {:ok, _pid} =
      start_supervised({PoolState, pool_name: pool_name, config: config}, id: pool_name)

    {:ok, _} = PoolState.register_channel(pool_name, self(), :chan_pt)

    assert :persistent_term.get({GrpcConnectionPool.Pool, pool_name, :channels}) == {:chan_pt}

    :ok = stop_supervised(pool_name)

    assert :persistent_term.get({GrpcConnectionPool.Pool, pool_name, :hot}, :missing) == :missing

    assert :persistent_term.get({GrpcConnectionPool.Pool, pool_name, :config}, :missing) ==
             :missing

    assert :persistent_term.get({GrpcConnectionPool.Pool, pool_name, :channels}, :missing) ==
             :missing
  end
end
