defmodule OcppProxy.UpstreamFunctionalTest do
  use ExUnit.Case, async: true

  alias OcppProxy.Test.{Certificates, FakeCsms}
  alias OcppProxy.Upstream

  @moduletag capture_log: true

  defp connect(url, opts \\ []) do
    defaults = [owner: self(), url: url, identity: "CP1", subprotocols: ["ocpp1.6"]]
    {:ok, upstream} = Upstream.start_link(Keyword.merge(defaults, opts))
    upstream
  end

  defp open(url, opts \\ []) do
    upstream = connect(url, opts)
    assert_receive {:upstream, ^upstream, {:open, "ocpp1.6"}}, 2000
    assert_receive {:csms, :connected, conn, request}, 2000
    {upstream, conn, request}
  end

  describe "the handshake" do
    # OCPP-J 1.6 section 3.1.1: the identity is percent-encoded in the path.
    test "keeps the identity as the station wrote it" do
      {_upstream, _conn, request} = open(FakeCsms.start().url, identity: "RDAM%20123")
      assert request.path == "/ocpp/RDAM%20123"
    end

    test "adds one slash between the URL and the identity" do
      {_upstream, _conn, request} = open(FakeCsms.start().url <> "/")
      assert request.path == "/ocpp/CP1"
    end

    test "passes the login and the subprotocols on" do
      csms = FakeCsms.start(subprotocol: "ocpp1.6")

      {_upstream, _conn, request} =
        open(csms.url, subprotocols: ["ocpp2.0.1", "ocpp1.6"], authorization: "Basic Q1AxOnB3")

      headers = Map.new(request.headers)
      assert headers["authorization"] == "Basic Q1AxOnB3"
      assert headers["sec-websocket-protocol"] == "ocpp2.0.1, ocpp1.6"
    end

    test "sends no login when the station sent none" do
      {_upstream, _conn, request} = open(FakeCsms.start().url)
      refute List.keymember?(request.headers, "authorization", 0)
    end

    # OCPP-J 1.6 section 3.2: a server without a shared subprotocol completes
    # the handshake without the header.
    test "reports that the CSMS picked no subprotocol" do
      upstream = connect(FakeCsms.start(subprotocol: nil).url)
      assert_receive {:upstream, ^upstream, {:open, nil}}, 2000
    end

    test "gives up when the CSMS picks a subprotocol that nobody offered" do
      upstream = connect(FakeCsms.start(subprotocol: "mqtt").url)
      assert_receive {:upstream, ^upstream, {:unreachable, :bad_subprotocol}}, 2000
    end

    test "reports the status of a refusal" do
      for status <- [401, 404, 500] do
        upstream = connect(FakeCsms.start(status: status).url)
        assert_receive {:upstream, ^upstream, {:refused, ^status}}, 2000
      end
    end

    test "reports a CSMS that does not listen" do
      csms = FakeCsms.start()
      FakeCsms.stop(csms)
      upstream = connect(csms.url)
      assert_receive {:upstream, ^upstream, {:unreachable, _reason}}, 2000
    end

    test "gives up on a server that never answers" do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      upstream = connect("ws://localhost:#{port}", connect_timeout: 100)
      assert_receive {:upstream, ^upstream, {:unreachable, :timeout}}, 2000
    end
  end

  describe "messages" do
    test "pass unchanged, with and without compression" do
      odd = ~s( [2 ,"1",\t"Heartbeat",{ "b":1.0,"a" : "é\\u00e9" }]\n)
      long = ~s([3,"1",{"x":"#{Base.encode64(:crypto.strong_rand_bytes(200_000))}"}])

      for compress <- [false, true] do
        {upstream, conn, _request} = open(FakeCsms.start(compress: compress).url)

        for text <- [odd, long, odd] do
          assert Upstream.send_text(upstream, text) == :ok
          assert_receive {:csms, :text, ^conn, ^text}, 2000
          FakeCsms.push(conn, text)
          assert_receive {:upstream, ^upstream, {:text, ^text}}, 2000
        end
      end
    end

    test "sent by the CSMS in the same packet as the handshake are not lost" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
      {:ok, port} = :inet.port(listener)
      upstream = connect("ws://localhost:#{port}")

      {:ok, socket} = :gen_tcp.accept(listener)
      {:ok, request} = :gen_tcp.recv(socket, 0)
      [_line, key] = Regex.run(~r/sec-websocket-key: (\S+)/i, request)
      accept = Base.encode64(:crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))

      :ok =
        :gen_tcp.send(socket, [
          "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: upgrade\r\n",
          "sec-websocket-protocol: ocpp1.6\r\nsec-websocket-accept: #{accept}\r\n\r\n",
          <<0x81, 5, "first">>,
          <<0x81, 6, "second">>
        ])

      assert_receive {:upstream, ^upstream, {:open, "ocpp1.6"}}, 2000
      assert_receive {:upstream, ^upstream, {:text, "first"}}, 2000
      assert_receive {:upstream, ^upstream, {:text, "second"}}, 2000
    end
  end

  describe "the end of the connection" do
    test "tells the close code of the CSMS" do
      {upstream, conn, _request} = open(FakeCsms.start().url)
      monitor = Process.monitor(upstream)
      FakeCsms.close(conn, 4001, "moved")
      assert_receive {:upstream, ^upstream, {:closed, 4001, "moved"}}, 2000
      assert_receive {:DOWN, ^monitor, :process, _pid, :normal}, 2000
    end

    # RFC 6455 section 7.1.5: 1006 stands for a connection lost without a
    # close frame.
    test "reports a lost connection as 1006" do
      {upstream, conn, _request} = open(FakeCsms.start().url)
      FakeCsms.drop(conn)
      assert_receive {:upstream, ^upstream, {:closed, 1006, _reason}}, 2000
    end

    test "closes towards the CSMS" do
      {upstream, conn, _request} = open(FakeCsms.start().url)
      assert Upstream.close(upstream, 1000, "bye") == :ok
      assert_receive {:csms, :closed, ^conn, :remote}, 2000
    end

    test "closes the CSMS connection when the owner ends" do
      csms = FakeCsms.start()
      test = self()

      owner =
        spawn(fn ->
          opts = [owner: self(), url: csms.url, identity: "CP1", subprotocols: ["ocpp1.6"]]
          {:ok, _upstream} = Upstream.start_link(opts)
          receive do: ({:upstream, _pid, {:open, _subprotocol}} -> send(test, :open))
          receive do: (:end -> :ok)
        end)

      assert_receive :open, 2000
      assert_receive {:csms, :connected, conn, _request}, 2000
      send(owner, :end)
      assert_receive {:csms, :closed, ^conn, _reason}, 2000
    end

    test "gives up on a CSMS that stops answering pings" do
      {upstream, conn, _request} = open(FakeCsms.start().url, ping_interval: 50)
      refute_receive {:upstream, ^upstream, {:closed, _code, _reason}}, 300
      :sys.suspend(conn)
      assert_receive {:upstream, ^upstream, {:closed, 1006, :ping_timeout}}, 2000
    end
  end

  describe "TLS" do
    @describetag :tmp_dir

    test "accepts a certificate from the configured CA", %{tmp_dir: dir} do
      for key <- [:ecdsa, :rsa] do
        tls = Certificates.create(dir, key: key)
        open(FakeCsms.start(tls: tls).url, ca_file: tls.ca)
      end
    end

    test "refuses another CA, another host and an expired certificate", %{tmp_dir: dir} do
      good = Certificates.create(dir)
      other_host = Certificates.create(dir, host: "other.example.com")
      expired = Certificates.create(dir, validity: {{2020, 1, 1}, {2021, 1, 1}})

      for {tls, ca} <- [
            {good, other_host.ca},
            {good, nil},
            {other_host, other_host.ca},
            {expired, expired.ca}
          ] do
        upstream = connect(FakeCsms.start(tls: tls).url, ca_file: ca)

        assert_receive {:upstream, ^upstream, {:unreachable, {:tls_alert, _alert}}}, 2000
        refute_received {:csms, :connected, _conn, _request}
      end
    end
  end
end
