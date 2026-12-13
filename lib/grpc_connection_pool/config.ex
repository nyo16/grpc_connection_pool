defmodule GrpcConnectionPool.Config do
  @moduledoc """
  Configuration module for gRPC connection pooling.

  This module provides a unified configuration interface that works with both
  production gRPC services and local/test environments with custom endpoints.

  ## Configuration Options

  - `:endpoint` - Connection endpoint configuration
    - `:type` - Either `:production`, `:local`, or any atom for different environments
    - `:host` - Hostname (required unless `:endpoints` is provided)
    - `:port` - Port number (required unless `:endpoints` is provided)
    - `:endpoints` - Optional list of `{host, port}` tuples for multi-endpoint pooling
    - `:ssl` - SSL configuration (default: auto-configured based on type)
    - `:credentials` - Custom gRPC credentials (overrides `:ssl`)
    - `:adapter` - gRPC client adapter module: `GRPC.Client.Adapters.Gun` (default)
      or `GRPC.Client.Adapters.Mint`
    - `:adapter_opts` - Extra options passed to the adapter
    - `:codec` - Codec module (default: `GRPC.Codec.Proto`)
    - `:compressor` - Request compressor module (default: `nil`)
    - `:accepted_compressors` - List of accepted response compressors (default: `[]`)
    - `:headers` - Default metadata headers attached to calls (default: `[]`)
    - `:retry_config` - Retry configuration metadata (kept for compatibility)
    - `:interceptors` - List of gRPC client interceptors (`module` or `{module, opts}`)
  - `:pool` - Pool configuration
    - `:size` - Initial number of connections in pool (default: `5`, must be `>= 1`)
    - `:name` - Pool name (default: `GrpcConnectionPool.Pool`)
    - `:strategy` - Channel selection strategy:
      - `:round_robin` (default) — Lock-free global atomics round-robin
      - `:sharded_round_robin` — Per-scheduler cache-line-padded round-robin (best multi-core scaling)
      - `:random` — Random selection
      - `:power_of_two` — Power-of-two-choices with cache-line-padded LFU tiebreak
      - `:least_in_flight` — Power-of-two-choices over live in-flight RPCs (use with `with_channel/3`)
      - `:peak_ewma` — Power-of-two-choices weighted by EWMA latency * (in_flight + 1)
      - `:scheduler_affinity` — Zero-write scheduler-pinned selection
      - `:consistent_hash` — Jump Consistent Hash (use with `key:` option)
      - Custom module implementing `GrpcConnectionPool.Strategy`
    - `:storage` - Channel table backend: `:ets` (default) or `:persistent_term` (zero-copy reads
      for stable pools)
    - `:max_streams` - Optional per-channel concurrent stream cap enforced by `with_channel/3`
      (default: `nil`)
    - `:drain_timeout` - Default timeout in ms for graceful draining via `drain/2` (default: `30_000`)
    - `:telemetry_interval` - Interval in ms for the periodic `:status` event (default: `5_000`)
    - `:telemetry_sample_rate` - Per-call `:get_channel` telemetry: `1` = emit every
      call (default), `0` = never, `N` = emit ~1-in-N
    - `:circuit_breaker` - Optional passive outlier ejection for `with_channel/3`:
      `[error_threshold: 5, cooldown_ms: 10_000]` (default: `nil`)
    - `:autoscaling` - Optional elastic scaling based on `with_channel/3` in-flight load:
      `[min_size: 2, max_size: 20, target_streams: 80, scale_up_threshold: 0.75, scale_down_threshold: 0.2, check_interval_ms: 5_000, cooldown_ms: 15_000]`
  - `:connection` - Connection-specific settings
    - `:keepalive` - HTTP/2 keepalive interval in milliseconds (default: `30_000`, `nil` to disable)
    - `:keepalive_tolerance` - Unacknowledged pings before closing (Mint adapter; default: `nil`)
    - `:health_check` - Whether to enable periodic connection health checks (default: `true`)
    - `:health_check_service` - Optional gRPC Health Checking Protocol service name (e.g. `""`)
      to probe via `grpc.health.v1.Health/Check` on each ping tick (default: `nil`)
    - `:ping_interval` - Interval in ms for periodic health checks (default: `25_000`, `nil` to disable)
    - `:max_connection_age` - Optional proactive make-before-break connection rotation age in ms
      (default: `nil`, defeats L4/Kubernetes HTTP/2 pod pinning)
    - `:max_connection_age_jitter` - Fractional jitter on `:max_connection_age` (default: `0.2`)
    - `:connect_timeout` - Per-attempt connect timeout in ms (default: `5_000`)
    - `:suppress_connection_errors` - Suppress connection error logs (default: `false`)
    - `:backoff_min` - Minimum reconnect backoff in ms (default: `1_000`)
    - `:backoff_max` - Maximum reconnect backoff in ms (default: `30_000`)
    - `:max_reconnect_attempts` - Max consecutive reconnect failures before worker stops (default: `5`)
    - `:flap_window` - Window in ms where a quick disconnect counts as a flap and keeps
      backoff escalating (default: `10_000`)

  > Note: adapter internal reconnect is disabled (`retry: 0`) so the pool's own
  > `Backoff` governs reconnection and connects to a dead endpoint fail fast.

  ## Examples

  ### Production Configuration

      {:ok, config} = GrpcConnectionPool.Config.production(
        host: "api.example.com",
        port: 443,
        pool_size: 10
      )

  ### Local / Custom Endpoint Configuration

      {:ok, config} = GrpcConnectionPool.Config.new(
        endpoint: [
          type: :local,
          host: "localhost",
          port: 9090
        ],
        pool: [
          size: 4,
          strategy: :sharded_round_robin,
          telemetry_sample_rate: 0
        ]
      )
  """

  @type endpoint_type :: atom()

  @type endpoint_config :: %{
          type: endpoint_type(),
          host: String.t() | nil,
          port: pos_integer() | nil,
          endpoints: [{String.t(), pos_integer()}] | nil,
          ssl: keyword() | boolean() | nil,
          # grpc_core 1.0.5 dropped GRPC.Credential.t/0; spell out the struct instead.
          credentials: %GRPC.Credential{ssl: [:ssl.tls_option()]} | nil,
          retry_config: retry_config() | nil,
          interceptors: [module() | {module(), term()}] | nil,
          adapter: module(),
          adapter_opts: keyword(),
          codec: module(),
          compressor: module() | nil,
          accepted_compressors: [module()],
          headers: keyword()
        }

  @type circuit_breaker_config :: %{
          error_threshold: pos_integer(),
          cooldown_ms: pos_integer()
        }

  @type autoscaling_config :: %{
          min_size: pos_integer(),
          max_size: pos_integer(),
          target_streams: pos_integer(),
          scale_up_threshold: float(),
          scale_down_threshold: float(),
          check_interval_ms: pos_integer(),
          cooldown_ms: pos_integer()
        }

  @type pool_config :: %{
          size: pos_integer(),
          name: atom() | nil,
          telemetry_interval: pos_integer(),
          telemetry_sample_rate: non_neg_integer(),
          strategy: atom(),
          storage: :ets | :persistent_term,
          max_streams: pos_integer() | nil,
          drain_timeout: pos_integer(),
          circuit_breaker: circuit_breaker_config() | nil,
          autoscaling: autoscaling_config() | nil
        }

  @type connection_config :: %{
          keepalive: pos_integer() | nil,
          keepalive_tolerance: pos_integer() | nil,
          health_check: boolean(),
          health_check_service: String.t() | nil,
          ping_interval: pos_integer() | nil,
          max_connection_age: pos_integer() | nil,
          max_connection_age_jitter: float(),
          connect_timeout: pos_integer(),
          suppress_connection_errors: boolean(),
          backoff_min: pos_integer(),
          backoff_max: pos_integer(),
          max_reconnect_attempts: pos_integer(),
          flap_window: pos_integer()
        }

  @type retry_config :: %{
          max_attempts: pos_integer(),
          base_delay: pos_integer(),
          max_delay: pos_integer()
        }

  @type t :: %__MODULE__{
          endpoint: endpoint_config(),
          pool: pool_config(),
          connection: connection_config()
        }

  defstruct endpoint: %{
              type: :production,
              host: nil,
              port: nil,
              endpoints: nil,
              ssl: nil,
              credentials: nil,
              retry_config: nil,
              interceptors: nil,
              adapter: GRPC.Client.Adapters.Gun,
              adapter_opts: [],
              codec: GRPC.Codec.Proto,
              compressor: nil,
              accepted_compressors: [],
              headers: []
            },
            pool: %{
              size: 5,
              name: nil,
              telemetry_interval: 5_000,
              telemetry_sample_rate: 1,
              strategy: :round_robin,
              storage: :ets,
              max_streams: nil,
              drain_timeout: 30_000,
              circuit_breaker: nil,
              autoscaling: nil
            },
            connection: %{
              keepalive: 30_000,
              keepalive_tolerance: nil,
              health_check: true,
              health_check_service: nil,
              ping_interval: 25_000,
              max_connection_age: nil,
              max_connection_age_jitter: 0.2,
              connect_timeout: 5_000,
              suppress_connection_errors: false,
              backoff_min: 1_000,
              backoff_max: 30_000,
              max_reconnect_attempts: 5,
              flap_window: 10_000
            }

  @doc """
  Creates a new pool configuration from keyword options.

  See module documentation for available options.
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, String.t()}
  def new(opts \\ []) do
    pool_cfg = build_pool_config(opts[:pool] || [])
    endpoint_cfg = build_endpoint_config(opts[:endpoint] || [])
    connection_cfg = build_connection_config(opts[:connection] || [])

    config = %__MODULE__{
      endpoint: endpoint_cfg,
      pool: pool_cfg,
      connection: connection_cfg
    }

    {:ok, config}
  rescue
    error -> {:error, "Invalid configuration: #{Exception.message(error)}"}
  end

  @doc """
  Creates a pool configuration from application environment variables.

  Looks for configuration under the specified application key:

      config :my_app, GrpcConnectionPool,
        endpoint: [type: :production, host: "api.example.com", port: 443],
        pool: [size: 10],
        connection: [keepalive: 45_000]

  """
  @spec from_env(atom(), atom()) :: {:ok, t()} | {:error, String.t()}
  def from_env(app, key \\ GrpcConnectionPool) do
    case Application.get_env(app, key) do
      nil -> new([])
      config when is_list(config) -> new(config)
      _ -> {:error, "Invalid configuration format in application environment"}
    end
  end

  @doc """
  Creates a production configuration with verified TLS.

  ## Options

  - `:host` - Hostname (required)
  - `:port` - Port (default: 443)
  - `:pool_size` - Number of connections (default: 5)
  - `:pool_name` - Pool name (default: auto-generated)
  - `:ssl` - SSL configuration (default: `default_production_ssl/0`)
  - `:strategy` - Selection strategy (default: `:round_robin`)
  - `:storage` - Storage backend (default: `:ets`)
  - `:adapter` - gRPC adapter (default: `GRPC.Client.Adapters.Gun`)
  """
  @spec production(keyword()) :: {:ok, t()} | {:error, String.t()}
  def production(opts \\ []) do
    host = opts[:host]

    if is_nil(host) do
      {:error, "host is required for production configuration"}
    else
      new(
        endpoint: [
          type: :production,
          host: host,
          port: opts[:port] || 443,
          ssl: opts[:ssl] || default_production_ssl(),
          adapter: opts[:adapter] || GRPC.Client.Adapters.Gun,
          interceptors: opts[:interceptors]
        ],
        pool: [
          size: opts[:pool_size] || 5,
          name: opts[:pool_name],
          strategy: opts[:strategy] || :round_robin,
          storage: opts[:storage] || :ets
        ]
      )
    end
  end

  @doc """
  Default TLS options for production endpoints: verify the peer certificate
  against the system CA store and check the hostname.

  On OTP 25+ this returns a fully-verifying config. On older OTP (no
  `:public_key.cacerts_get/0`) it returns `[]` and logs a warning, since there
  is no portable system-CA accessor — set `:ssl` explicitly in that case.
  """
  @spec default_production_ssl() :: keyword()
  def default_production_ssl do
    if Code.ensure_loaded?(:public_key) and function_exported?(:public_key, :cacerts_get, 0) do
      [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 3,
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]
    else
      require Logger

      Logger.warning(
        "grpc_connection_pool: OTP < 25 has no system CA accessor; production TLS " <>
          "will use library defaults. Set :ssl explicitly (e.g. cacertfile:) to verify peers."
      )

      []
    end
  end

  @doc """
  Creates a local/test configuration without SSL.

  ## Options

  - `:host` - Hostname (default: "localhost")
  - `:port` - Port (default: 9090)
  - `:pool_size` - Number of connections (default: 3)
  - `:pool_name` - Pool name (default: auto-generated)
  - `:strategy` - Selection strategy (default: `:round_robin`)
  - `:storage` - Storage backend (default: `:ets`)
  - `:adapter` - gRPC adapter (default: `GRPC.Client.Adapters.Gun`)
  """
  @spec local(keyword()) :: {:ok, t()} | {:error, String.t()}
  def local(opts \\ []) do
    new(
      endpoint: [
        type: :local,
        host: opts[:host] || "localhost",
        port: opts[:port] || 9090,
        adapter: opts[:adapter] || GRPC.Client.Adapters.Gun,
        interceptors: opts[:interceptors],
        retry_config: [
          max_attempts: 3,
          base_delay: 1000,
          max_delay: 5000
        ]
      ],
      pool: [
        size: opts[:pool_size] || 3,
        name: opts[:pool_name],
        strategy: opts[:strategy] || :round_robin,
        storage: opts[:storage] || :ets
      ]
    )
  end

  @doc """
  Gets the gRPC connection endpoint from the configuration.

  Returns a tuple of `{host, port, options}` suitable for `GRPC.Stub.connect/2`.
  """
  @spec get_endpoint(t()) :: {String.t(), pos_integer(), keyword()}
  def get_endpoint(%__MODULE__{endpoint: endpoint, connection: connection}) do
    {host, port} = endpoint_for_index(endpoint, 0)
    opts = build_connection_opts(endpoint, connection)
    {host, port, opts}
  end

  @doc """
  Gets the retry configuration for connection attempts.
  """
  @spec get_retry_config(t()) :: retry_config() | nil
  def get_retry_config(%__MODULE__{endpoint: endpoint}) do
    endpoint.retry_config
  end

  @doc false
  @spec build_channel_and_opts(t(), non_neg_integer()) ::
          {module(), GrpcConnectionPool.Pool.channel(), keyword()}
  def build_channel_and_opts(%__MODULE__{endpoint: endpoint, connection: connection}, index \\ 0) do
    {host, port} = endpoint_for_index(endpoint, index)
    adapter = Map.get(endpoint, :adapter, GRPC.Client.Adapters.Gun)
    cred = resolve_credential(endpoint)
    scheme = if cred, do: "https", else: "http"
    interceptors = init_interceptors(endpoint.interceptors || [])
    compressor = Map.get(endpoint, :compressor)
    accepted = build_compressor_list(compressor, Map.get(endpoint, :accepted_compressors, []))

    hostname =
      if is_binary(host) and ipv6_literal?(host), do: "[#{host}]", else: host

    channel = %GRPC.Channel{
      host: host,
      hostname: hostname,
      port: port,
      scheme: scheme,
      cred: cred,
      ref: nil,
      adapter: adapter,
      codec: Map.get(endpoint, :codec, GRPC.Codec.Proto),
      interceptors: interceptors,
      compressor: compressor,
      accepted_compressors: accepted,
      headers: Map.get(endpoint, :headers, [])
    }

    adapter_opts = build_adapter_opts(adapter, endpoint, connection, host)
    {adapter, channel, adapter_opts}
  end

  # Private functions

  defp endpoint_for_index(%{endpoints: [_ | _] = endpoints}, index) do
    Enum.at(endpoints, rem(index, length(endpoints)))
  end

  defp endpoint_for_index(%{host: host, port: port}, _index), do: {host, port}

  defp resolve_credential(endpoint) do
    cond do
      endpoint.credentials -> endpoint.credentials
      endpoint.ssl -> GRPC.Credential.new(ssl: endpoint.ssl)
      true -> nil
    end
  end

  defp build_endpoint_config(opts) do
    type = opts[:type] || :production
    adapter = Keyword.get(opts, :adapter, GRPC.Client.Adapters.Gun)
    endpoints = opts[:endpoints]

    {host, port} =
      case endpoints do
        [{first_host, first_port} | _] ->
          {opts[:host] || first_host, opts[:port] || first_port}

        _ ->
          {opts[:host], opts[:port]}
      end

    base = %{
      type: type,
      host: host,
      port: port,
      endpoints: endpoints,
      ssl: opts[:ssl],
      credentials: opts[:credentials],
      retry_config: build_retry_config(opts[:retry_config] || []),
      interceptors: opts[:interceptors],
      adapter: adapter,
      adapter_opts: Keyword.get(opts, :adapter_opts, []),
      codec: Keyword.get(opts, :codec, GRPC.Codec.Proto),
      compressor: Keyword.get(opts, :compressor, nil),
      accepted_compressors: Keyword.get(opts, :accepted_compressors, []),
      headers: Keyword.get(opts, :headers, [])
    }

    validate_endpoint_config!(base)
    validate_production_tls!(opts, base)
    validate_adapter!(adapter)
    base
  end

  defp build_pool_config(opts) do
    size = Keyword.get(opts, :size, 5)
    telemetry_interval = Keyword.get(opts, :telemetry_interval, 5_000)
    telemetry_sample_rate = Keyword.get(opts, :telemetry_sample_rate, 1)
    strategy = Keyword.get(opts, :strategy, :round_robin)
    storage = Keyword.get(opts, :storage, :ets)
    max_streams = Keyword.get(opts, :max_streams, nil)
    drain_timeout = Keyword.get(opts, :drain_timeout, 30_000)
    circuit_breaker = build_circuit_breaker_config(opts[:circuit_breaker])
    autoscaling = build_autoscaling_config(opts[:autoscaling], size, max_streams)

    validate_pos_integer!(:size, size)
    validate_pos_integer!(:telemetry_interval, telemetry_interval)
    validate_non_neg_integer!(:telemetry_sample_rate, telemetry_sample_rate)
    validate_storage!(storage)
    if max_streams != nil, do: validate_pos_integer!(:max_streams, max_streams)
    validate_pos_integer!(:drain_timeout, drain_timeout)

    %{
      size: size,
      name: opts[:name],
      telemetry_interval: telemetry_interval,
      telemetry_sample_rate: telemetry_sample_rate,
      strategy: strategy,
      storage: storage,
      max_streams: max_streams,
      drain_timeout: drain_timeout,
      circuit_breaker: circuit_breaker,
      autoscaling: autoscaling
    }
  end

  defp build_circuit_breaker_config(nil), do: nil
  defp build_circuit_breaker_config(false), do: nil

  defp build_circuit_breaker_config(opts) when is_list(opts) do
    error_threshold = Keyword.get(opts, :error_threshold, 5)
    cooldown_ms = Keyword.get(opts, :cooldown_ms, 10_000)
    validate_pos_integer!(:error_threshold, error_threshold)
    validate_pos_integer!(:cooldown_ms, cooldown_ms)
    %{error_threshold: error_threshold, cooldown_ms: cooldown_ms}
  end

  defp build_circuit_breaker_config(%{error_threshold: _, cooldown_ms: _} = map), do: map

  defp build_circuit_breaker_config(other) do
    raise ArgumentError, "circuit_breaker must be a keyword list or nil, got: #{inspect(other)}"
  end

  defp build_autoscaling_config(nil, _size, _max_streams), do: nil
  defp build_autoscaling_config(false, _size, _max_streams), do: nil

  defp build_autoscaling_config(opts, size, max_streams) when is_list(opts) do
    min_size = Keyword.get(opts, :min_size, 1)
    max_size = Keyword.get(opts, :max_size, max(size * 2, min_size))
    target_streams = Keyword.get(opts, :target_streams, max_streams || 100)
    scale_up_threshold = Keyword.get(opts, :scale_up_threshold, 0.75)
    scale_down_threshold = Keyword.get(opts, :scale_down_threshold, 0.2)
    check_interval_ms = Keyword.get(opts, :check_interval_ms, 5_000)
    cooldown_ms = Keyword.get(opts, :cooldown_ms, 15_000)

    validate_pos_integer!(:min_size, min_size)
    validate_pos_integer!(:max_size, max_size)
    validate_pos_integer!(:target_streams, target_streams)
    validate_pos_integer!(:check_interval_ms, check_interval_ms)
    validate_pos_integer!(:cooldown_ms, cooldown_ms)

    if min_size > max_size do
      raise ArgumentError,
            "autoscaling :min_size (#{min_size}) must be <= :max_size (#{max_size})"
    end

    if not is_number(scale_up_threshold) or scale_up_threshold <= 0 or scale_up_threshold > 1 do
      raise ArgumentError, "autoscaling :scale_up_threshold must be in (0, 1]"
    end

    if not is_number(scale_down_threshold) or scale_down_threshold < 0 or
         scale_down_threshold >= scale_up_threshold do
      raise ArgumentError,
            "autoscaling :scale_down_threshold must be >= 0 and < :scale_up_threshold"
    end

    %{
      min_size: min_size,
      max_size: max_size,
      target_streams: target_streams,
      scale_up_threshold: scale_up_threshold / 1,
      scale_down_threshold: scale_down_threshold / 1,
      check_interval_ms: check_interval_ms,
      cooldown_ms: cooldown_ms
    }
  end

  defp build_autoscaling_config(other, _size, _max_streams) do
    raise ArgumentError, "autoscaling must be a keyword list or nil, got: #{inspect(other)}"
  end

  defp build_connection_config(opts) do
    keepalive = Keyword.get(opts, :keepalive, 30_000)
    keepalive_tolerance = Keyword.get(opts, :keepalive_tolerance, nil)
    health_check = Keyword.get(opts, :health_check, true) != false
    health_check_service = Keyword.get(opts, :health_check_service, nil)
    # Use Keyword.get so explicit `ping_interval: nil` actually disables pinging.
    ping_interval = Keyword.get(opts, :ping_interval, 25_000)
    max_connection_age = Keyword.get(opts, :max_connection_age, nil)
    max_connection_age_jitter = Keyword.get(opts, :max_connection_age_jitter, 0.2)
    connect_timeout = Keyword.get(opts, :connect_timeout, 5_000)
    suppress_connection_errors = Keyword.get(opts, :suppress_connection_errors, false)
    backoff_min = Keyword.get(opts, :backoff_min, 1_000)
    backoff_max = Keyword.get(opts, :backoff_max, 30_000)
    max_reconnect_attempts = Keyword.get(opts, :max_reconnect_attempts, 5)
    flap_window = Keyword.get(opts, :flap_window, 10_000)

    if keepalive != nil, do: validate_pos_integer!(:keepalive, keepalive)
    if ping_interval != nil, do: validate_pos_integer!(:ping_interval, ping_interval)

    if max_connection_age != nil,
      do: validate_pos_integer!(:max_connection_age, max_connection_age)

    validate_pos_integer!(:connect_timeout, connect_timeout)
    validate_pos_integer!(:backoff_min, backoff_min)
    validate_pos_integer!(:backoff_max, backoff_max)
    validate_pos_integer!(:max_reconnect_attempts, max_reconnect_attempts)
    validate_non_neg_integer!(:flap_window, flap_window)

    if backoff_min > backoff_max do
      raise ArgumentError, "backoff_min (#{backoff_min}) must be <= backoff_max (#{backoff_max})"
    end

    if not is_number(max_connection_age_jitter) or max_connection_age_jitter < 0 or
         max_connection_age_jitter >= 1 do
      raise ArgumentError, "max_connection_age_jitter must be in [0, 1)"
    end

    %{
      keepalive: keepalive,
      keepalive_tolerance: keepalive_tolerance,
      health_check: health_check,
      health_check_service: health_check_service,
      ping_interval: ping_interval,
      max_connection_age: max_connection_age,
      max_connection_age_jitter: max_connection_age_jitter / 1,
      connect_timeout: connect_timeout,
      suppress_connection_errors: suppress_connection_errors,
      backoff_min: backoff_min,
      backoff_max: backoff_max,
      max_reconnect_attempts: max_reconnect_attempts,
      flap_window: flap_window
    }
  end

  defp build_retry_config([]), do: nil

  defp build_retry_config(opts) do
    %{
      max_attempts: opts[:max_attempts] || 3,
      base_delay: opts[:base_delay] || 1000,
      max_delay: opts[:max_delay] || 5000
    }
  end

  defp build_connection_opts(endpoint, connection) do
    adapter = Map.get(endpoint, :adapter, GRPC.Client.Adapters.Gun)
    {host, _port} = endpoint_for_index(endpoint, 0)
    adapter_opts = build_adapter_opts(adapter, endpoint, connection, host)

    base_opts = [
      adapter: adapter,
      adapter_opts: adapter_opts
    ]

    # Add credentials if specified
    cred_opts =
      case resolve_credential(endpoint) do
        nil -> []
        cred -> [cred: cred]
      end

    # Add interceptors if specified
    interceptor_opts =
      if endpoint.interceptors != nil and endpoint.interceptors != [] do
        [interceptors: endpoint.interceptors]
      else
        []
      end

    base_opts ++ cred_opts ++ interceptor_opts
  end

  defp build_adapter_opts(GRPC.Client.Adapters.Mint, endpoint, connection, host) do
    user_opts = Map.get(endpoint, :adapter_opts, [])

    base =
      [retry: 0, notify_drain: true]
      |> maybe_put_opt(:keepalive, connection.keepalive)
      |> maybe_put_opt(:keepalive_tolerance, Map.get(connection, :keepalive_tolerance))

    merged = Keyword.merge(base, user_opts) |> Keyword.put(:retry, 0)

    if is_binary(host) and ipv6_literal?(host) do
      transport_opts = Keyword.get(merged, :transport_opts, [])

      if Keyword.has_key?(transport_opts, :inet6) do
        merged
      else
        Keyword.put(merged, :transport_opts, Keyword.put(transport_opts, :inet6, true))
      end
    else
      merged
    end
  end

  defp build_adapter_opts(_gun_or_custom, endpoint, connection, _host) do
    user_opts = Map.get(endpoint, :adapter_opts, [])
    user_http2 = Keyword.get(user_opts, :http2_opts, %{})

    http2_opts =
      case connection.keepalive do
        nil -> user_http2
        keepalive -> Map.put_new(user_http2, :keepalive, keepalive)
      end

    user_opts
    |> Keyword.put(:retry, 0)
    |> Keyword.put_new(:await_timeout, Map.get(connection, :connect_timeout, 5_000))
    |> Keyword.put(:http2_opts, http2_opts)
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp init_interceptors(interceptors) do
    Enum.map(interceptors, fn
      {interceptor, opts} -> {interceptor, interceptor.init(opts)}
      interceptor -> {interceptor, interceptor.init([])}
    end)
  end

  defp build_compressor_list(compressor, accepted) when is_list(accepted) do
    [compressor | accepted]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp ipv6_literal?(host) do
    match?({:ok, {_, _, _, _, _, _, _, _}}, :inet.parse_address(String.to_charlist(host)))
  end

  defp validate_endpoint_config!(%{endpoints: endpoints}) when is_list(endpoints) do
    if endpoints == [] do
      raise ArgumentError, "endpoints must be a non-empty list of {host, port} tuples"
    end

    Enum.each(endpoints, fn
      {host, port} when is_binary(host) and is_integer(port) and port > 0 ->
        :ok

      other ->
        raise ArgumentError,
              "each entry in endpoints must be {host, port}, got: #{inspect(other)}"
    end)

    :ok
  end

  defp validate_endpoint_config!(%{host: nil}),
    do: raise(ArgumentError, "host is required for endpoint configuration")

  defp validate_endpoint_config!(%{port: nil}),
    do: raise(ArgumentError, "port is required for endpoint configuration")

  defp validate_endpoint_config!(_), do: :ok

  # An *explicit* :production endpoint with neither :ssl nor :credentials would
  # silently connect over plaintext h2c. Refuse it — the caller must opt into
  # TLS (`ssl: [...]` / `credentials:`) or use `type: :local` for plaintext.
  # Only fires when the caller explicitly passes `type: :production`; a defaulted
  # type stays permissive for local/test usage.
  defp validate_production_tls!(opts, %{ssl: nil, credentials: nil}) do
    if opts[:type] == :production do
      raise(
        ArgumentError,
        "production endpoint requires TLS: set :ssl (e.g. ssl: GrpcConnectionPool.Config.default_production_ssl()) " <>
          "or :credentials, or use type: :local for an explicit plaintext connection"
      )
    end

    :ok
  end

  defp validate_production_tls!(_opts, _base), do: :ok

  defp validate_adapter!(adapter) when is_atom(adapter) do
    unless Code.ensure_loaded?(adapter) do
      raise ArgumentError,
            "adapter module #{inspect(adapter)} is not available. " <>
              "Ensure its dependency (e.g. :gun or :mint) is added to mix.exs."
    end

    :ok
  end

  defp validate_adapter!(other) do
    raise ArgumentError, "adapter must be a module atom, got: #{inspect(other)}"
  end

  defp validate_storage!(storage) when storage in [:ets, :persistent_term], do: :ok

  defp validate_storage!(other) do
    raise ArgumentError, "storage must be :ets or :persistent_term, got: #{inspect(other)}"
  end

  defp validate_pos_integer!(_name, val) when is_integer(val) and val > 0, do: :ok

  defp validate_pos_integer!(name, val) do
    raise ArgumentError, "#{name} must be a positive integer, got: #{inspect(val)}"
  end

  defp validate_non_neg_integer!(_name, val) when is_integer(val) and val >= 0, do: :ok

  defp validate_non_neg_integer!(name, val) do
    raise ArgumentError, "#{name} must be a non-negative integer, got: #{inspect(val)}"
  end
end
