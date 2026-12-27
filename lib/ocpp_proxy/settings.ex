defmodule OcppProxy.Settings do
  @moduledoc """
  The settings of the proxy, read from environment variables.

  `load/1` checks every variable and returns all the problems in one answer,
  so an operator can fix them in one go. No error text repeats a password.
  """

  @type address :: {:inet.ip_address() | :any, :inet.port_number()}

  @type t :: %__MODULE__{
          main_url: String.t(),
          database_url: String.t(),
          listen_address: address(),
          admin_address: address(),
          tls_cert_file: Path.t() | nil,
          tls_key_file: Path.t() | nil,
          main_ca_file: Path.t() | nil,
          log_retention_days: pos_integer(),
          log_level: :debug | :info | :warning | :error
        }

  @derive {Inspect, except: [:database_url]}
  @enforce_keys [:main_url, :database_url]
  defstruct [
    :main_url,
    :database_url,
    :tls_cert_file,
    :tls_key_file,
    :main_ca_file,
    listen_address: {:any, 9000},
    admin_address: {{127, 0, 0, 1}, 9090},
    log_retention_days: 90,
    log_level: :info
  ]

  @variables [
    main_url: {"OCPP_PROXY_MAIN_URL", :required, :csms_url},
    database_url: {"OCPP_PROXY_DATABASE_URL", :required, :database_url},
    listen_address: {"OCPP_PROXY_LISTEN_ADDRESS", :optional, :address},
    admin_address: {"OCPP_PROXY_ADMIN_ADDRESS", :optional, :address},
    tls_cert_file: {"OCPP_PROXY_TLS_CERT_FILE", :optional, :file},
    tls_key_file: {"OCPP_PROXY_TLS_KEY_FILE", :optional, :file},
    main_ca_file: {"OCPP_PROXY_MAIN_CA_FILE", :optional, :file},
    log_retention_days: {"OCPP_PROXY_LOG_RETENTION_DAYS", :optional, :days},
    log_level: {"OCPP_PROXY_LOG_LEVEL", :optional, :log_level}
  ]

  @log_levels %{"debug" => :debug, "info" => :info, "warning" => :warning, "error" => :error}

  @doc "Reads the settings from a map of environment variables."
  @spec load(%{optional(String.t()) => String.t()}) :: {:ok, t()} | {:error, [String.t()]}
  def load(env) do
    env = Map.reject(env, fn {_name, value} -> value == "" end)

    case tls_pair_errors(env) do
      [] -> read(env, @variables, [])
      errors -> read(env, Keyword.drop(@variables, [:tls_cert_file, :tls_key_file]), errors)
    end
  end

  @doc "The options of the database connection."
  @spec database_options(t()) :: keyword()
  def database_options(%__MODULE__{database_url: url}) do
    uri = URI.parse(url)
    {mode, query} = (uri.query || "") |> URI.decode_query() |> Map.pop("sslmode")
    query = if query == %{}, do: nil, else: URI.encode_query(query)
    [url: URI.to_string(%{uri | query: query}), ssl: mode == "verify-full"]
  end

  defp read(env, variables, errors) do
    {values, more_errors} =
      Enum.reduce(variables, {[], []}, fn {field, {name, presence, kind}}, {values, errors} ->
        case read_variable(env[name], presence, kind) do
          :default -> {values, errors}
          {:ok, value} -> {[{field, value} | values], errors}
          :required -> {values, ["#{name} is required" | errors]}
          {:error, problem} -> {values, ["#{name}: #{problem}" | errors]}
        end
      end)

    case Enum.reverse(more_errors) ++ errors do
      [] -> {:ok, struct!(__MODULE__, values)}
      errors -> {:error, errors}
    end
  end

  defp read_variable(nil, :required, _kind), do: :required
  defp read_variable(nil, :optional, _kind), do: :default
  defp read_variable(text, _presence, kind), do: parse(kind, text)

  defp tls_pair_errors(env) do
    if is_map_key(env, "OCPP_PROXY_TLS_CERT_FILE") == is_map_key(env, "OCPP_PROXY_TLS_KEY_FILE") do
      []
    else
      ["set OCPP_PROXY_TLS_CERT_FILE and OCPP_PROXY_TLS_KEY_FILE together, or neither"]
    end
  end

  # The proxy adds the station identity to the end of the path (OCPP-J 1.6
  # section 3.1.1), so the URL holds no query and no fragment. The login comes
  # from the station, so the URL holds no user either.
  defp parse(:csms_url, text) do
    case URI.new(text) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["ws", "wss"] and host not in [nil, ""] ->
        {:ok, text}

      _other ->
        {:error, "use a ws:// or wss:// URL without user, query or fragment"}
    end
  end

  defp parse(:database_url, text) do
    case URI.new(text) do
      {:ok, %URI{scheme: scheme, host: host, path: "/" <> database, query: query}}
      when scheme in ["postgres", "postgresql"] and host not in [nil, ""] and database != "" ->
        if URI.decode_query(query || "")["sslmode"] in [nil, "disable", "verify-full"],
          do: {:ok, text},
          else: {:error, "use sslmode=disable or sslmode=verify-full"}

      _other ->
        {:error, "use postgres://USER:PASSWORD@HOST:PORT/DATABASE"}
    end
  end

  defp parse(:address, text) do
    with [_all, host, port] <- Regex.run(~r/\A(|[0-9.]+|\[[0-9A-Fa-f:.]+\]):([0-9]{1,5})\z/, text),
         {:ok, ip} <- parse_ip(host),
         port when port in 1..65_535 <- String.to_integer(port) do
      {:ok, {ip, port}}
    else
      _other -> {:error, "use IP:PORT or :PORT, for example :9000"}
    end
  end

  defp parse(:file, path) do
    case File.open(path, [:read], fn _file -> :ok end) do
      {:ok, :ok} -> {:ok, path}
      {:error, reason} -> {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp parse(:days, text) do
    case Integer.parse(text) do
      {days, ""} when days >= 1 -> {:ok, days}
      _other -> {:error, "use a whole number of days, 1 or more"}
    end
  end

  defp parse(:log_level, text) do
    case @log_levels do
      %{^text => level} -> {:ok, level}
      _other -> {:error, "use debug, info, warning or error"}
    end
  end

  defp parse_ip(""), do: {:ok, :any}

  defp parse_ip(host) do
    host
    |> String.trim_leading("[")
    |> String.trim_trailing("]")
    |> to_charlist()
    |> :inet.parse_strict_address()
  end
end
