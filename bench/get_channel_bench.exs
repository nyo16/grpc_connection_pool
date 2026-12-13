# Benchee benchmark for GrpcConnectionPool hot paths
#
# Measures:
# 1. Single-process throughput: ETS vs :persistent_term storage (with realistic TLS-sized channel)
# 2. True parallel multi-core contention (`parallel: 8`) across selection strategies
# 3. `get_channel/1` vs lock-free scoped `with_channel/2`
# 4. `Pool.status/1` overhead
#
# Run: mix run bench/get_channel_bench.exs

alias GrpcConnectionPool.{Config, Pool, PoolState}

Logger.configure(level: :warning)

defmodule BenchHelper do
  @moduledoc false

  def setup_pool(pool_name, size, opts \\ []) do
    strategy = Keyword.get(opts, :strategy, :round_robin)
    storage = Keyword.get(opts, :storage, :ets)
    sample_rate = Keyword.get(opts, :telemetry_sample_rate, 0)

    {:ok, config} =
      Config.new(
        endpoint: [type: :local, host: "localhost", port: 50051],
        pool: [
          size: size,
          name: pool_name,
          strategy: strategy,
          storage: storage,
          telemetry_sample_rate: sample_rate
        ],
        connection: [ping_interval: nil, suppress_connection_errors: true]
      )

    {:ok, state_pid} = PoolState.start_link(pool_name: pool_name, config: config)

    # Simulate a realistic production TLS channel with system CA bundle so
    # credential-stripping + storage differences are accurately reflected.
    prod_cred = GRPC.Credential.new(ssl: Config.default_production_ssl())

    mock_channel = %GRPC.Channel{
      host: "api.example.com",
      port: 443,
      scheme: "https",
      cred: prod_cred,
      adapter: GRPC.Client.Adapters.Gun,
      adapter_payload: %{conn_pid: self()}
    }

    holders =
      for _ <- 1..size do
        pid = spawn(fn -> Process.sleep(:infinity) end)
        {:ok, _slot} = PoolState.register_channel(pool_name, pid, mock_channel)
        pid
      end

    {pool_name, state_pid, holders}
  end

  def teardown({_pool_name, state_pid, holders}) do
    Enum.each(holders, &Process.exit(&1, :kill))
    if Process.alive?(state_pid), do: GenServer.stop(state_pid)
  end
end

IO.puts(String.duplicate("=", 68))
IO.puts("GrpcConnectionPool Benchmark — Hot Path & Multi-Core Contention")
IO.puts(String.duplicate("=", 68))

# 1. Storage backend comparison: :ets (stripped cred + lookup_element) vs :persistent_term (zero-copy)
ets_pool = BenchHelper.setup_pool(:bench_ets, 10, storage: :ets, strategy: :round_robin)
pt_pool = BenchHelper.setup_pool(:bench_pt, 10, storage: :persistent_term, strategy: :round_robin)

Benchee.run(
  %{
    "get_channel (:ets, sample_rate=0)" => fn -> Pool.get_channel(:bench_ets) end,
    "get_channel (:persistent_term, sample_rate=0)" => fn -> Pool.get_channel(:bench_pt) end,
    "with_channel (:ets, sample_rate=0)" => fn -> Pool.with_channel(:bench_ets, fn _ch -> :ok end) end,
    "with_channel (:persistent_term, sample_rate=0)" => fn ->
      Pool.with_channel(:bench_pt, fn _ch -> :ok end)
    end,
    "Pool.status/1" => fn -> Pool.status(:bench_ets) end
  },
  time: 3,
  warmup: 1,
  memory_time: 1,
  print: [benchmarking: true, configuration: false]
)

BenchHelper.teardown(ets_pool)
BenchHelper.teardown(pt_pool)

# 2. Multi-core parallel contention across selection strategies (parallel: 8)
IO.puts("\n" <> String.duplicate("=", 68))
IO.puts("Parallel multi-core strategy comparison (parallel: 8, pool_size: 10)")
IO.puts(String.duplicate("=", 68))

strategies = [
  :round_robin,
  :sharded_round_robin,
  :scheduler_affinity,
  :random,
  :power_of_two,
  :least_in_flight,
  :peak_ewma,
  :consistent_hash
]

pools =
  for strat <- strategies do
    name = :"bench_strat_#{strat}"
    {strat, name, BenchHelper.setup_pool(name, 10, strategy: strat, storage: :ets)}
  end

Benchee.run(
  Map.new(pools, fn {strat, name, _} ->
    {"#{strat}", fn -> Pool.get_channel(name) end}
  end),
  time: 3,
  warmup: 1,
  parallel: 8,
  print: [benchmarking: true, configuration: false]
)

Enum.each(pools, fn {_, _, handle} -> BenchHelper.teardown(handle) end)
