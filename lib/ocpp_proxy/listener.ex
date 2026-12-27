defmodule OcppProxy.Listener do
  @moduledoc """
  The WebSocket server for the stations.

  Options:

  - `:main`: the URL and the CA file of the main CSMS;
  - `:systems`: the other systems (`OcppProxy.System`);
  - `:takeover`: the rules of a takeover, or `nil` for none;
  - `:address`: the IP address and the port;
  - `:tls`: `%{cert_file: path, key_file: path}`, or `nil` for plain `ws://`;
  - `:ping_interval`: the time between two WebSocket pings, in milliseconds.
  """

  alias OcppProxy.StationPlug

  # Deflate never shrinks data more than 1,032 times, so this turns off the
  # limit of the library, which repeated OCPP messages exceed. StationPlug
  # limits the size of a message and the memory of a connection instead.
  @max_inflate_ratio 1_100

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    {ip, port} = Keyword.fetch!(opts, :address)
    plug_opts = Keyword.take(opts, [:main, :systems, :takeover, :ping_interval])

    bandit_opts = [
      plug: {StationPlug, plug_opts},
      ip: ip,
      port: port,
      startup_log: false,
      # OCPP-J runs on HTTP/1.1 only.
      http_2_options: [enabled: false],
      websocket_options: [
        max_inflate_ratio: @max_inflate_ratio,
        max_fragmented_message_size: StationPlug.max_message_size()
      ],
      thousand_island_options: [num_connections: :infinity, transport_options: tls(opts[:tls])]
    ]

    Supervisor.child_spec({Bandit, bandit_opts ++ certificate(opts[:tls])}, id: __MODULE__)
  end

  @doc "The port in use, for a listener that started on port 0."
  @spec port(pid()) :: :inet.port_number()
  def port(listener) do
    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    port
  end

  defp certificate(nil), do: [scheme: :http]

  defp certificate(%{cert_file: cert_file, key_file: key_file}) do
    [scheme: :https, certfile: cert_file, keyfile: key_file]
  end

  # OCPP 2.0.1 A00.FR.313: TLS 1.2 or later.
  defp tls(nil), do: []

  defp tls(_files) do
    [versions: [:"tlsv1.3", :"tlsv1.2"], ciphers: ciphers(), honor_cipher_order: true]
  end

  # OCPP 2.0.1 A00.FR.318 names four cipher suites for TLS 1.2: the two with
  # ECDSA and the two with an RSA key exchange. Erlang leaves out the last two
  # unless we ask for them. The two ECDHE-RSA suites are here because they are
  # safer, for the stations that know them.
  defp ciphers do
    tls_1_2 =
      Enum.map(
        [
          ~c"ECDHE-ECDSA-AES256-GCM-SHA384",
          ~c"ECDHE-ECDSA-AES128-GCM-SHA256",
          ~c"ECDHE-RSA-AES256-GCM-SHA384",
          ~c"ECDHE-RSA-AES128-GCM-SHA256",
          ~c"AES256-GCM-SHA384",
          ~c"AES128-GCM-SHA256"
        ],
        &:ssl.str_to_suite/1
      )

    :ssl.cipher_suites(:exclusive, :"tlsv1.3") ++ tls_1_2
  end
end
