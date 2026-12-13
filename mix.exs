defmodule GrpcConnectionPool.MixProject do
  use Mix.Project

  @version "0.6.0"
  @source_url "https://github.com/nyo16/grpc_connection_pool"

  def project do
    [
      app: :grpc_connection_pool,
      version: @version,
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      docs: docs(),
      package: package(),
      description: description(),
      source_url: @source_url,
      test_coverage: [tool: ExCoveralls],
      dialyzer: [
        plt_file: {:no_warn, "priv/plts/dialyzer.plt"},
        plt_add_apps: [:mix, :ex_unit],
        # See .dialyzer_ignore.exs for why each filter exists. list_unused_filters
        # turns a stale filter into an error, so suppressions can't outlive their cause.
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters: true
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :public_key, :ssl]
    ]
  end

  # test/support holds shared test helpers (e.g. the Cowboy h2c server) compiled
  # only in the test environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  def cli do
    [
      preferred_envs: [
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.post": :test,
        "coveralls.html": :test,
        "coveralls.cobertura": :test
      ]
    ]
  end

  defp description do
    """
    A flexible and robust gRPC connection pooling library for Elixir.
    Features environment-agnostic configuration, connection warming, health monitoring,
    and automatic retry logic with exponential backoff and jitter.
    """
  end

  defp package do
    [
      description: description(),
      files: ~w(lib .formatter.exs mix.exs README* LICENSE* CHANGELOG*),
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "Documentation" => "https://hexdocs.pm/grpc_connection_pool",
        "Changelog" => "#{@source_url}/blob/master/CHANGELOG.md"
      },
      maintainers: ["Niko Maroulis"]
    ]
  end

  defp docs do
    [
      main: "GrpcConnectionPool",
      source_url: @source_url,
      source_ref: "v#{@version}",
      extras: [
        "README.md": [title: "Overview"],
        "CHANGELOG.md": [title: "Changelog"],
        LICENSE: [title: "License"]
      ],
      groups_for_modules: [
        Core: [GrpcConnectionPool, GrpcConnectionPool.Pool, GrpcConnectionPool.Drainer],
        Configuration: [GrpcConnectionPool.Config],
        Strategies: [
          GrpcConnectionPool.Strategy,
          GrpcConnectionPool.Strategy.RoundRobin,
          GrpcConnectionPool.Strategy.ShardedRoundRobin,
          GrpcConnectionPool.Strategy.Random,
          GrpcConnectionPool.Strategy.PowerOfTwo,
          GrpcConnectionPool.Strategy.LeastInFlight,
          GrpcConnectionPool.Strategy.PeakEwma,
          GrpcConnectionPool.Strategy.SchedulerAffinity,
          GrpcConnectionPool.Strategy.ConsistentHash
        ],
        Internal: [
          GrpcConnectionPool.Worker,
          GrpcConnectionPool.PoolState,
          GrpcConnectionPool.PoolCoordinator,
          GrpcConnectionPool.Backoff
        ]
      ]
    ]
  end

  defp deps do
    [
      {:backoff, "~> 1.1"},
      {:grpc, "~> 1.0"},
      # grpc >= 1.0 makes gun optional; we use the default Gun adapter, so require it
      # explicitly. Floor is 2.4: gun 2.4.0 added the `invalid_request_headers`
      # validation that mitigates CVE-2026-43966 (CRLF injection via cowlib), which
      # has no cowlib-side fix. grpc 1.0 caps gun below 2.5; grpc 1.1 pins ~> 2.7.0.
      {:gun, "~> 2.4"},
      # Security floors for transitive runtime deps, so consumers that only bump
      # grpc_connection_pool also get the fixed versions (gun and grpc_core cap them;
      # these only raise the minimum):
      # cowlib >= 2.21.0 (via gun) fixes CVE-2026-43969 (cookie header injection).
      {:cowlib, ">= 2.21.0"},
      # protobuf >= 0.17.1 (via grpc_core) fixes CVE-2026-104635 (Protobuf.JSON recursion).
      {:protobuf, ">= 0.17.1"},
      {:telemetry, "~> 1.0"},
      {:ex_doc, "~> 0.31", only: :dev, runtime: false},
      {:excoveralls, "~> 0.18", only: :test},
      {:benchee, "~> 1.0", only: :dev},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      # Optional for authentcating with GCP
      {:goth, "~> 1.4", only: :test},
      # Optional dependencies for testing and development

      {:googleapis_proto_ex, "~> 0.4.0", only: :test},
      # grpc >= 1.0 is client-only (no GRPC.Server); tests stand up a bare HTTP/2
      # listener with Cowboy to exercise the real connect path.
      {:cowboy, "~> 2.14", only: :test}
    ]
  end
end
