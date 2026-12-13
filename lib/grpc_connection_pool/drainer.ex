defmodule GrpcConnectionPool.Drainer do
  @moduledoc """
  Supervision-tree child that gracefully drains one or more gRPC connection
  pools during application shutdown.

  OTP supervisors shut down their children in **reverse start order**. Place
  `GrpcConnectionPool.Drainer` **after** your pool(s) in your application's
  supervision tree so that on `SIGTERM` / `Application.stop/1`:

  1. `Drainer` terminates first and calls `GrpcConnectionPool.drain/2` on each
     configured pool.
  2. Each pool immediately stops accepting new checkouts (`{:error, :draining}`)
     while allowing all active `with_channel/2,3` RPCs to finish up to `:timeout`.
  3. Once drained (or on timeout), `Drainer` exits and the supervisor proceeds
     to shut down the pool and disconnect all underlying gRPC sockets cleanly.

  ## Usage in an Application Supervision Tree

      defmodule MyApp.Application do
        use Application

        @impl true
        def start(_type, _args) do
          {:ok, config} =
            GrpcConnectionPool.Config.production(
              host: "api.example.com",
              pool_name: MyApp.GrpcPool,
              pool_size: 10
            )

          children = [
            {GrpcConnectionPool, config},
            # Other workers / Phoenix Endpoint ...
            # Placed AFTER the pool so OTP drains it BEFORE stopping the pool:
            {GrpcConnectionPool.Drainer, pool: MyApp.GrpcPool, timeout: 15_000}
          ]

          Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
        end
      end

  ## Draining Multiple Pools Concurrently

      {GrpcConnectionPool.Drainer,
       pools: [MyApp.UsersPool, MyApp.PaymentsPool],
       timeout: 20_000}

  ## Options

  - `:pool` — Single pool name atom to drain (default: `GrpcConnectionPool.Pool`)
  - `:pools` — List of pool names to drain concurrently (overrides `:pool`)
  - `:timeout` — Maximum time in milliseconds to wait for in-flight RPCs to
    complete (default: `30_000`). The child spec automatically sets
    `shutdown: timeout + 5_000` so the supervisor gives draining enough time to
    finish.
  - `:disconnect` — Whether to terminate pool workers immediately after drain
    completes (default: `false`; the supervisor stops the pool next).
  - `:name` — Optional registered process name.
  """

  use GenServer
  require Logger

  alias GrpcConnectionPool.Pool

  @default_timeout 30_000
  @shutdown_margin_ms 5_000

  @doc """
  Returns a child specification with `shutdown` sized to cover `:timeout`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    pools = extract_pools(opts)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    id = Keyword.get(opts, :id, {__MODULE__, pools})

    %{
      id: id,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: timeout + @shutdown_margin_ms
    }
  end

  @doc """
  Starts the drainer process.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    gen_opts =
      case Keyword.get(opts, :name) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @impl GenServer
  def init(opts) do
    # Trap exits so supervisor shutdown invokes terminate/2 and drains the pools.
    Process.flag(:trap_exit, true)

    pools = extract_pools(opts)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    disconnect? = Keyword.get(opts, :disconnect, false)

    {:ok, %{pools: pools, timeout: timeout, disconnect: disconnect?}}
  end

  @impl GenServer
  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, %{pools: [pool], timeout: timeout, disconnect: disconnect?}) do
    drain_one(pool, timeout, disconnect?)
    :ok
  end

  def terminate(_reason, %{pools: pools, timeout: timeout, disconnect: disconnect?}) do
    pools
    |> Task.async_stream(
      fn pool -> drain_one(pool, timeout, disconnect?) end,
      max_concurrency: length(pools),
      timeout: timeout + @shutdown_margin_ms,
      on_timeout: :kill_task
    )
    |> Stream.run()

    :ok
  end

  defp drain_one(pool, timeout, disconnect?) do
    case Pool.drain(pool, timeout: timeout, disconnect: disconnect?) do
      :ok ->
        Logger.debug("Gracefully drained gRPC pool #{inspect(pool)}")

      {:error, {:timeout, remaining}} ->
        Logger.warning(
          "Timed out draining gRPC pool #{inspect(pool)} after #{timeout}ms with #{remaining} in-flight RPC(s)"
        )

      {:error, :pool_not_found} ->
        :ok
    end
  end

  defp extract_pools(opts) do
    case Keyword.get(opts, :pools) do
      [_ | _] = pools -> pools
      _ -> [Keyword.get(opts, :pool, Pool)]
    end
  end
end
