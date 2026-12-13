defmodule GrpcConnectionPool.AdvancedPoolTest do
  @moduledoc """
  Tests for scoped `with_channel/2,3`, `:persistent_term` backend, graceful
  draining (`Pool.drain/2` and `GrpcConnectionPool.Drainer`), `:rest_for_one`
  crash recovery, `max_connection_age` rotation, Mint adapter, circuit breaker,
  `max_streams` admission control, consistent-hash routing, and autoscaling.
  """
  use ExUnit.Case, async: false

  alias GrpcConnectionPool.{Config, Drainer, Pool, PoolState, TestServer}

  setup do
    {ref, port} = TestServer.start!()
    pool_name = :"AdvPool_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      safe_stop(pool_name)
      TestServer.stop(ref)
    end)

    %{ref: ref, port: port, pool_name: pool_name}
  end

  describe "with_channel/2,3 — in-flight tracking, max_streams, retry, circuit breaker" do
    test "tracks in-flight count and always releases even on raised exception", ctx do
      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [size: 2, name: ctx.pool_name, strategy: :least_in_flight],
          connection: [ping_interval: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert :ok = Pool.await_ready(ctx.pool_name, 5_000)

      parent = self()

      task =
        Task.async(fn ->
          Pool.with_channel(ctx.pool_name, fn %GRPC.Channel{} ->
            send(parent, :entered)

            receive do
              :release -> :done
            end
          end)
        end)

      assert_receive :entered, 2_000
      assert Pool.status(ctx.pool_name).in_flight == 1

      send(task.pid, :release)
      assert Task.await(task) == :done
      assert Pool.status(ctx.pool_name).in_flight == 0

      # Verify exception still decrements in-flight counter
      assert_raise RuntimeError, "boom", fn ->
        Pool.with_channel(ctx.pool_name, fn _ch -> raise "boom" end)
      end

      assert Pool.status(ctx.pool_name).in_flight == 0
    end

    test "enforces max_streams per channel and overflows across healthy slots", ctx do
      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [size: 2, name: ctx.pool_name, max_streams: 1, strategy: :round_robin],
          connection: [ping_interval: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert TestServer.wait_until(fn -> Pool.status(ctx.pool_name).current_size == 2 end, 5_000)

      parent = self()

      holders =
        for i <- 1..2 do
          Task.async(fn ->
            Pool.with_channel(ctx.pool_name, fn _ch ->
              send(parent, {:held, i})

              receive do
                :release -> :ok
              end
            end)
          end)
        end

      assert_receive {:held, 1}, 2_000
      assert_receive {:held, 2}, 2_000

      # Both slots are at max_streams=1 -> third caller gets :max_streams_reached
      assert {:error, :max_streams_reached} =
               Pool.with_channel(ctx.pool_name, fn _ch -> :should_not_run end)

      Enum.each(holders, &send(&1.pid, :release))
      assert [:ok, :ok] = Task.await_many(holders)

      # Capacity is freed immediately
      assert :recovered = Pool.with_channel(ctx.pool_name, fn _ch -> :recovered end)
    end

    test "retries on UNAVAILABLE using a different channel when retry: true", ctx do
      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [size: 2, name: ctx.pool_name],
          connection: [ping_interval: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert TestServer.wait_until(fn -> Pool.status(ctx.pool_name).current_size == 2 end, 5_000)

      {:ok, agent} = Agent.start_link(fn -> [] end)

      result =
        Pool.with_channel(ctx.pool_name, [retry: true], fn ch ->
          seen =
            Agent.get_and_update(agent, fn list ->
              {list, [ch.adapter_payload.conn_pid | list]}
            end)

          if seen == [] do
            {:error, GRPC.RPCError.exception(GRPC.Status.unavailable(), "transient")}
          else
            {:ok, :succeeded_on_retry}
          end
        end)

      assert result == {:ok, :succeeded_on_retry}
      pids = Agent.get(agent, & &1)
      assert length(pids) == 2
      assert length(Enum.uniq(pids)) == 2
      Agent.stop(agent)
    end

    test "passive circuit breaker ejects failing slot and emits telemetry", ctx do
      test_pid = self()
      handler = "cb-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:grpc_connection_pool, :channel, :circuit_open],
        fn event, meas, meta, _ -> send(test_pid, {:cb, event, meas, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [
            size: 2,
            name: ctx.pool_name,
            circuit_breaker: [error_threshold: 2, cooldown_ms: 5_000]
          ],
          connection: [ping_interval: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert TestServer.wait_until(fn -> Pool.status(ctx.pool_name).current_size == 2 end, 5_000)

      # Hammer the same slot using a fixed key until circuit opens
      for _ <- 1..2 do
        Pool.with_channel(ctx.pool_name, [key: "bad-slot"], fn _ch ->
          {:error, GRPC.RPCError.exception(GRPC.Status.unavailable(), "down")}
        end)
      end

      assert_receive {:cb, [:grpc_connection_pool, :channel, :circuit_open],
                      %{cooldown_ms: 5_000}, %{pool_name: pool_name, slot: bad_slot}},
                     1_000

      assert pool_name == ctx.pool_name

      # Next call for the same key should bypass the ejected slot
      {:ok, bad_ch} = {:ok, :ets.lookup_element(Pool.ets_table_name(ctx.pool_name), bad_slot, 2)}

      Pool.with_channel(ctx.pool_name, [key: "bad-slot"], fn ch ->
        refute ch.adapter_payload.conn_pid == bad_ch.adapter_payload.conn_pid
        :ok
      end)
    end
  end

  describe "graceful draining (Pool.drain/2 and Drainer child spec)" do
    test "Pool.drain/2 rejects new calls and waits for in-flight RPCs to complete", ctx do
      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [size: 2, name: ctx.pool_name],
          connection: [ping_interval: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert :ok = Pool.await_ready(ctx.pool_name, 5_000)

      parent = self()

      rpc_task =
        Task.async(fn ->
          Pool.with_channel(ctx.pool_name, fn _ch ->
            send(parent, :rpc_started)
            Process.sleep(150)
            :rpc_completed
          end)
        end)

      assert_receive :rpc_started, 2_000

      drain_task = Task.async(fn -> Pool.drain(ctx.pool_name, timeout: 5_000) end)

      # Wait briefly for draining flag to flip
      assert TestServer.wait_until(
               fn -> Pool.status(ctx.pool_name).status == :draining end,
               1_000
             )

      # New callers are immediately rejected with {:error, :draining}
      assert {:error, :draining} = Pool.get_channel(ctx.pool_name)
      assert {:error, :draining} = Pool.with_channel(ctx.pool_name, fn _ch -> :nope end)

      # Both drain and the in-flight RPC succeed cleanly
      assert :ok = Task.await(drain_task, 5_000)
      assert :rpc_completed = Task.await(rpc_task, 5_000)
    end

    test "Pool.drain/2 returns {:error, {:timeout, remaining}} when calls exceed timeout", ctx do
      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [size: 1, name: ctx.pool_name],
          connection: [ping_interval: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert :ok = Pool.await_ready(ctx.pool_name, 5_000)

      parent = self()

      stuck_task =
        Task.async(fn ->
          Pool.with_channel(ctx.pool_name, fn _ch ->
            send(parent, :stuck)

            receive do
              :done -> :ok
            end
          end)
        end)

      assert_receive :stuck, 2_000
      assert {:error, {:timeout, 1}} = Pool.drain(ctx.pool_name, timeout: 80)

      send(stuck_task.pid, :done)
      assert :ok = Task.await(stuck_task)
    end

    test "Drainer placed after Pool in supervision tree drains before Pool stops", ctx do
      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [size: 2, name: ctx.pool_name],
          connection: [ping_interval: nil]
        )

      children = [
        {GrpcConnectionPool, config},
        {Drainer, pool: ctx.pool_name, timeout: 5_000}
      ]

      {:ok, app_sup} = Supervisor.start_link(children, strategy: :one_for_one)
      assert :ok = Pool.await_ready(ctx.pool_name, 5_000)

      parent = self()

      rpc_task =
        Task.async(fn ->
          Pool.with_channel(ctx.pool_name, fn %GRPC.Channel{adapter_payload: %{conn_pid: pid}} ->
            send(parent, :rpc_in_flight)
            Process.sleep(150)
            # Connection must STILL be alive because Drainer waited before Pool stopped!
            Process.alive?(pid)
          end)
        end)

      assert_receive :rpc_in_flight, 2_000

      # Stopping app_sup terminates Drainer FIRST (reverse order), draining our RPC,
      # and only THEN stops Pool and closes sockets.
      :ok = Supervisor.stop(app_sup, :normal, 10_000)

      assert Task.await(rpc_task, 5_000) == true
    end
  end

  describe "storage backend, :rest_for_one recovery, rotation, Mint adapter, autoscaling" do
    test ":persistent_term storage serves zero-copy channels and cleans up on stop", ctx do
      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [
            size: 2,
            name: ctx.pool_name,
            storage: :persistent_term,
            strategy: :sharded_round_robin
          ],
          connection: [ping_interval: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert TestServer.wait_until(fn -> Pool.status(ctx.pool_name).current_size == 2 end, 5_000)

      assert {:ok, %GRPC.Channel{cred: nil}} = Pool.get_channel(ctx.pool_name)
      assert :ok = Pool.with_channel(ctx.pool_name, fn %GRPC.Channel{} -> :ok end)

      # Consistent hash via :key option works with :persistent_term backend too
      {:ok, ch1} = Pool.get_channel(ctx.pool_name, key: "user-123")
      {:ok, ch2} = Pool.get_channel(ctx.pool_name, key: "user-123")
      assert ch1.adapter_payload.conn_pid == ch2.adapter_payload.conn_pid

      :ok = Pool.stop(ctx.pool_name)

      assert :persistent_term.get({Pool, ctx.pool_name, :hot}, :missing) == :missing
      assert :persistent_term.get({Pool, ctx.pool_name, :channels}, :missing) == :missing
    end

    @tag :capture_log
    test "PoolState crash triggers :rest_for_one recovery and workers re-register", ctx do
      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [size: 2, name: ctx.pool_name],
          connection: [ping_interval: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert TestServer.wait_until(fn -> Pool.status(ctx.pool_name).current_size == 2 end, 5_000)

      old_state_pid = Process.whereis(PoolState.process_name(ctx.pool_name))
      Process.exit(old_state_pid, :kill)

      assert TestServer.wait_until(
               fn ->
                 new_pid = Process.whereis(PoolState.process_name(ctx.pool_name))

                 is_pid(new_pid) and new_pid != old_state_pid and
                   Pool.status(ctx.pool_name).status == :healthy
               end,
               5_000
             )

      assert {:ok, %GRPC.Channel{}} = Pool.get_channel(ctx.pool_name)
    end

    test "max_connection_age performs make-before-break rotation", ctx do
      test_pid = self()
      handler = "rot-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:grpc_connection_pool, :channel, :rotated],
        fn event, meas, meta, _ -> send(test_pid, {:rotated, event, meas, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [size: 1, name: ctx.pool_name],
          connection: [
            ping_interval: nil,
            max_connection_age: 120,
            max_connection_age_jitter: 0.0
          ]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert :ok = Pool.await_ready(ctx.pool_name, 5_000)

      {:ok, %GRPC.Channel{adapter_payload: %{conn_pid: initial_pid}}} =
        Pool.get_channel(ctx.pool_name)

      assert_receive {:rotated, [:grpc_connection_pool, :channel, :rotated], _,
                      %{reason: :max_connection_age}},
                     3_000

      {:ok, %GRPC.Channel{adapter_payload: %{conn_pid: rotated_pid}}} =
        Pool.get_channel(ctx.pool_name)

      assert rotated_pid != initial_pid
      assert Process.alive?(rotated_pid)
    end

    test "works with GRPC.Client.Adapters.Mint adapter", ctx do
      {:ok, config} =
        Config.new(
          endpoint: [
            type: :local,
            host: "localhost",
            port: ctx.port,
            adapter: GRPC.Client.Adapters.Mint
          ],
          pool: [size: 2, name: ctx.pool_name],
          connection: [ping_interval: nil, keepalive: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert TestServer.wait_until(fn -> Pool.status(ctx.pool_name).current_size == 2 end, 5_000)

      assert {:ok, %GRPC.Channel{adapter: GRPC.Client.Adapters.Mint}} =
               Pool.get_channel(ctx.pool_name)

      :ok = Pool.stop(ctx.pool_name)
    end

    test "TelemetryReporter emits live expected_size after scale_up", ctx do
      test_pid = self()
      handler = "tr-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:grpc_connection_pool, :pool, :status],
        fn _event, meas, meta, _ ->
          if meta.pool_name == ctx.pool_name, do: send(test_pid, {:status_tick, meas})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [size: 2, name: ctx.pool_name, telemetry_interval: 50],
          connection: [ping_interval: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert :ok = Pool.await_ready(ctx.pool_name, 5_000)

      {:ok, 4} = Pool.scale_up(ctx.pool_name, 2)

      assert TestServer.wait_until(
               fn ->
                 receive do
                   {:status_tick, %{expected_size: 4}} -> true
                   {:status_tick, _} -> false
                 after
                   100 -> false
                 end
               end,
               2_000
             )
    end

    test "elastic autoscaling scales up under load and scales down when idle", ctx do
      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: ctx.port],
          pool: [
            size: 1,
            name: ctx.pool_name,
            autoscaling: [
              min_size: 1,
              max_size: 3,
              target_streams: 2,
              scale_up_threshold: 0.5,
              scale_down_threshold: 0.1,
              check_interval_ms: 40,
              cooldown_ms: 40
            ]
          ],
          connection: [ping_interval: nil]
        )

      {:ok, _} = Pool.start_link(config, name: ctx.pool_name)
      assert :ok = Pool.await_ready(ctx.pool_name, 5_000)

      parent = self()

      # Hold 2 concurrent streams on size=1 (utilization = 1.0 >= 0.5) -> triggers scale up
      holders =
        for i <- 1..2 do
          Task.async(fn ->
            Pool.with_channel(ctx.pool_name, fn _ch ->
              send(parent, {:busy, i})

              receive do
                :release -> :ok
              end
            end)
          end)
        end

      assert_receive {:busy, 1}, 2_000
      assert_receive {:busy, 2}, 2_000

      assert TestServer.wait_until(fn -> Pool.status(ctx.pool_name).expected_size >= 2 end, 2_000)

      # Release load (utilization = 0.0 <= 0.1) -> triggers scale down back to min_size=1
      Enum.each(holders, &send(&1.pid, :release))
      Task.await_many(holders)

      assert TestServer.wait_until(fn -> Pool.status(ctx.pool_name).expected_size == 1 end, 2_000)
    end
  end

  defp safe_stop(pool_name) do
    Pool.stop(pool_name)
  catch
    :exit, _ -> :ok
  end
end
