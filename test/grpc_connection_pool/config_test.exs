defmodule GrpcConnectionPool.ConfigTest do
  use ExUnit.Case, async: true

  alias GrpcConnectionPool.Config

  describe "interceptors configuration" do
    test "new/1 accepts interceptors in endpoint config" do
      {:ok, config} =
        Config.new(
          endpoint: [
            host: "localhost",
            port: 9090,
            interceptors: [MyApp.LoggingInterceptor, MyApp.AuthInterceptor]
          ]
        )

      assert config.endpoint.interceptors == [MyApp.LoggingInterceptor, MyApp.AuthInterceptor]
    end

    test "interceptors default to nil when not specified" do
      {:ok, config} = Config.new(endpoint: [host: "localhost", port: 9090])
      assert config.endpoint.interceptors == nil
    end

    test "get_endpoint includes interceptors in options when present" do
      {:ok, config} =
        Config.new(
          endpoint: [
            host: "localhost",
            port: 9090,
            interceptors: [MyApp.TestInterceptor]
          ]
        )

      {host, port, opts} = Config.get_endpoint(config)

      assert host == "localhost"
      assert port == 9090
      assert opts[:interceptors] == [MyApp.TestInterceptor]
    end

    test "get_endpoint excludes interceptors from options when nil" do
      {:ok, config} = Config.new(endpoint: [host: "localhost", port: 9090])

      {_host, _port, opts} = Config.get_endpoint(config)

      refute Keyword.has_key?(opts, :interceptors)
    end

    test "get_endpoint excludes interceptors from options when empty list" do
      {:ok, config} =
        Config.new(
          endpoint: [
            host: "localhost",
            port: 9090,
            interceptors: []
          ]
        )

      {_host, _port, opts} = Config.get_endpoint(config)

      refute Keyword.has_key?(opts, :interceptors)
    end

    test "multiple interceptors are preserved in order" do
      interceptors = [
        FirstInterceptor,
        SecondInterceptor,
        ThirdInterceptor,
        FourthInterceptor
      ]

      {:ok, config} =
        Config.new(
          endpoint: [
            host: "localhost",
            port: 9090,
            interceptors: interceptors
          ]
        )

      assert config.endpoint.interceptors == interceptors

      {_host, _port, opts} = Config.get_endpoint(config)
      assert opts[:interceptors] == interceptors
    end

    test "interceptors work with SSL configuration" do
      {:ok, config} =
        Config.new(
          endpoint: [
            host: "secure.example.com",
            port: 443,
            ssl: [verify: :verify_peer],
            interceptors: [MyApp.AuthInterceptor]
          ]
        )

      {_host, _port, opts} = Config.get_endpoint(config)

      assert opts[:interceptors] == [MyApp.AuthInterceptor]
      assert opts[:cred]
    end

    test "interceptors work with custom credentials" do
      cred = GRPC.Credential.new(ssl: [verify: :verify_peer])

      {:ok, config} =
        Config.new(
          endpoint: [
            host: "secure.example.com",
            port: 443,
            credentials: cred,
            interceptors: [MyApp.MetricsInterceptor]
          ]
        )

      {_host, _port, opts} = Config.get_endpoint(config)

      assert opts[:interceptors] == [MyApp.MetricsInterceptor]
      assert opts[:cred] == cred
    end
  end

  describe "endpoint type configuration" do
    test "interceptors work with production type" do
      {:ok, config} =
        Config.new(
          endpoint: [
            type: :production,
            host: "api.example.com",
            port: 443,
            ssl: [verify: :verify_peer],
            interceptors: [MyApp.ProdInterceptor]
          ]
        )

      assert config.endpoint.type == :production
      assert config.endpoint.interceptors == [MyApp.ProdInterceptor]
    end

    test "interceptors work with local type" do
      {:ok, config} =
        Config.new(
          endpoint: [
            type: :local,
            host: "localhost",
            port: 9090,
            interceptors: [MyApp.DebugInterceptor]
          ]
        )

      assert config.endpoint.type == :local
      assert config.endpoint.interceptors == [MyApp.DebugInterceptor]
    end

    test "interceptors work with custom type" do
      {:ok, config} =
        Config.new(
          endpoint: [
            type: :staging,
            host: "staging.example.com",
            port: 443,
            interceptors: [MyApp.StagingInterceptor]
          ]
        )

      assert config.endpoint.type == :staging
      assert config.endpoint.interceptors == [MyApp.StagingInterceptor]
    end
  end

  describe "production TLS safety" do
    test "production endpoint without ssl or credentials is rejected" do
      assert {:error, reason} =
               Config.new(endpoint: [type: :production, host: "api.example.com", port: 443])

      assert reason =~ "production endpoint requires TLS"
    end

    test "production endpoint with explicit ssl is accepted" do
      assert {:ok, config} =
               Config.new(
                 endpoint: [type: :production, host: "api.example.com", port: 443, ssl: []]
               )

      assert config.endpoint.type == :production
    end

    test "local endpoint does not require TLS" do
      assert {:ok, config} = Config.new(endpoint: [type: :local, host: "localhost", port: 9090])
      assert config.endpoint.type == :local
    end

    @tag skip: not function_exported?(:public_key, :cacerts_get, 0)
    test "production/1 defaults to verifying TLS (OTP 25+)" do
      {:ok, config} = Config.production(host: "api.example.com", port: 443)
      assert config.endpoint.ssl[:verify] == :verify_peer
      assert config.endpoint.ssl[:cacerts] != nil
    end
  end

  describe "backward compatibility" do
    test "local/1 helper does not include interceptors by default" do
      {:ok, config} = Config.local(host: "localhost", port: 9090)

      assert config.endpoint.interceptors == nil
    end

    test "production/1 helper does not include interceptors by default" do
      {:ok, config} = Config.production(host: "api.example.com", port: 443)

      assert config.endpoint.interceptors == nil
    end

    test "existing configurations without interceptors continue to work" do
      {:ok, config} =
        Config.new(
          endpoint: [
            host: "localhost",
            port: 9090,
            ssl: []
          ],
          pool: [
            size: 10,
            name: MyApp.TestPool
          ],
          connection: [
            keepalive: 60_000,
            health_check: true
          ]
        )

      assert config.endpoint.host == "localhost"
      assert config.endpoint.port == 9090
      assert config.pool.size == 10
      assert config.connection.keepalive == 60_000
      assert config.endpoint.interceptors == nil

      {_host, _port, opts} = Config.get_endpoint(config)
      refute Keyword.has_key?(opts, :interceptors)
    end
  end

  describe "config fixes and new options" do
    test "ping_interval: nil disables pinging instead of falling back to 25_000" do
      {:ok, config} =
        Config.new(
          endpoint: [type: :local, host: "localhost", port: 9090],
          connection: [ping_interval: nil]
        )

      assert config.connection.ping_interval == nil
    end

    test "struct defaults include telemetry_sample_rate and storage" do
      config = %Config{}
      assert config.pool.telemetry_sample_rate == 1
      assert config.pool.storage == :ets
    end

    test "rejects invalid pool size, storage, backoff range, and autoscaling thresholds" do
      assert {:error, _} =
               Config.new(
                 endpoint: [type: :local, host: "localhost", port: 9090],
                 pool: [size: 0]
               )

      assert {:error, _} =
               Config.new(
                 endpoint: [type: :local, host: "localhost", port: 9090],
                 pool: [storage: :invalid]
               )

      assert {:error, _} =
               Config.new(
                 endpoint: [type: :local, host: "localhost", port: 9090],
                 connection: [backoff_min: 5_000, backoff_max: 1_000]
               )

      assert {:error, _} =
               Config.new(
                 endpoint: [type: :local, host: "localhost", port: 9090],
                 pool: [autoscaling: [min_size: 10, max_size: 2]]
               )
    end

    test "supports multi-endpoint list and distributes workers across endpoints" do
      {:ok, config} =
        Config.new(
          endpoint: [
            type: :local,
            endpoints: [{"node1.internal", 50_051}, {"node2.internal", 50_052}]
          ]
        )

      {_adapter, ch0, _opts} = Config.build_channel_and_opts(config, 0)
      {_adapter, ch1, _opts} = Config.build_channel_and_opts(config, 1)
      {_adapter, ch2, _opts} = Config.build_channel_and_opts(config, 2)

      assert {ch0.host, ch0.port} == {"node1.internal", 50_051}
      assert {ch1.host, ch1.port} == {"node2.internal", 50_052}
      assert {ch2.host, ch2.port} == {"node1.internal", 50_051}
    end

    test "supports Mint adapter and :persistent_term storage" do
      {:ok, config} =
        Config.new(
          endpoint: [
            type: :local,
            host: "localhost",
            port: 9090,
            adapter: GRPC.Client.Adapters.Mint
          ],
          pool: [storage: :persistent_term, max_streams: 100]
        )

      assert config.endpoint.adapter == GRPC.Client.Adapters.Mint
      assert config.pool.storage == :persistent_term
      assert config.pool.max_streams == 100
    end
  end
end
