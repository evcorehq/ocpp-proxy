defmodule OcppProxy.RelayFunctionalTest do
  use ExUnit.Case, async: true

  alias OcppProxy.Listener
  alias OcppProxy.Test.{Certificates, FakeCsms, FakeStation}

  @moduletag capture_log: true

  # Starts a proxy in front of a CSMS and returns its port.
  defp proxy(csms, opts \\ []) do
    options = [main: %{url: csms.url, ca_file: nil}, address: {{127, 0, 0, 1}, 0}] ++ opts
    listener = start_supervised!({Listener, options}, id: make_ref())
    Listener.port(listener)
  end

  defp identity, do: "CP#{System.unique_integer([:positive])}"

  defp connect(port, opts \\ []) do
    FakeStation.start(Keyword.merge([port: port, path: "/ocpp/#{identity()}"], opts))
  end

  defp pair(port, opts \\ []) do
    station = connect(port, opts)
    assert_receive {:station, ^station, {:open, headers}}
    assert_receive {:csms, :connected, conn, request}
    %{station: station, conn: conn, headers: headers, request: request}
  end

  describe "the handshake" do
    test "takes the identity from the last segment of the path" do
      port = proxy(FakeCsms.start())
      assert pair(port, path: "/any/prefix/RDAM%20123").request.path == "/ocpp/RDAM%20123"
    end

    test "passes the login on" do
      port = proxy(FakeCsms.start())
      headers = Map.new(pair(port, authorization: "Basic Q1AxOnB3").request.headers)
      assert headers["authorization"] == "Basic Q1AxOnB3"
    end

    test "gives the station the subprotocol that the CSMS picked" do
      port = proxy(FakeCsms.start(subprotocol: "ocpp1.6"))
      %{headers: headers} = pair(port, subprotocols: ["ocpp2.0.1", "ocpp1.6"])
      assert headers["sec-websocket-protocol"] == "ocpp1.6"
    end

    # OCPP-J 1.6 section 3.2: without a shared subprotocol, the server
    # completes the handshake without the header and closes the connection.
    test "without a shared subprotocol ends as with the CSMS itself" do
      port = proxy(FakeCsms.start(subprotocol: nil))
      %{station: station, conn: conn, headers: headers} = pair(port, subprotocols: ["ocpp1.5"])
      refute is_map_key(headers, "sec-websocket-protocol")
      FakeCsms.close(conn, 1002)
      assert_receive {:station, ^station, {:closed, 1002}}
    end

    test "gives the station the status of a refusal" do
      for status <- [401, 404, 500] do
        station = connect(proxy(FakeCsms.start(status: status)))
        assert_receive {:station, ^station, {:refused, ^status}}
      end
    end

    test "answers 502 when the CSMS address is not a WebSocket endpoint" do
      station = connect(proxy(FakeCsms.start(status: 200)))
      assert_receive {:station, ^station, {:refused, 502}}
    end

    test "answers 503 when the CSMS cannot be reached" do
      csms = FakeCsms.start()
      FakeCsms.stop(csms)
      station = connect(proxy(csms))
      assert_receive {:station, ^station, {:refused, 503}}
    end

    test "answers 404 to a path without an identity" do
      port = proxy(FakeCsms.start())

      for path <- ["/", "/ocpp/"] do
        station = connect(port, path: path)
        assert_receive {:station, ^station, {:refused, 404}}
      end
    end

    # RFC 3986 section 2.1 and OCPP-J 1.6 section 3.1.1.
    test "answers 404 to an identity with broken percent-encoding" do
      port = proxy(FakeCsms.start())

      for path <- ["/ocpp/CP%2", "/ocpp/CP%zz", "/ocpp/%FF"] do
        {:ok, socket} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])

        :ok =
          :gen_tcp.send(socket, [
            "GET #{path} HTTP/1.1\r\nhost: localhost\r\nconnection: upgrade\r\n",
            "upgrade: websocket\r\nsec-websocket-version: 13\r\n",
            "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
          ])

        assert {:ok, "HTTP/1.1 404" <> _rest} = :gen_tcp.recv(socket, 0, 2000)
      end
    end

    test "answers 426 to a request that is not a WebSocket" do
      port = proxy(FakeCsms.start())
      {:ok, conn} = Mint.HTTP.connect(:http, "localhost", port)
      {:ok, conn, _ref} = Mint.HTTP.request(conn, "GET", "/ocpp/CP1", [], nil)
      assert_receive message
      assert {:ok, _conn, [{:status, _status_ref, 426} | _rest]} = Mint.HTTP.stream(conn, message)
    end
  end

  describe "messages" do
    test "pass in order and byte for byte in both directions" do
      %{station: station, conn: conn} = pair(proxy(FakeCsms.start()))

      texts =
        for number <- 1..50, do: ~s( [2,"#{number}",\t"A",{ "z":1.0, "a":"é\\u00e9" ,"a":2}]\n)

      Enum.each(texts, &FakeStation.send_text(station, &1))
      Enum.each(texts, &FakeCsms.push(conn, &1))

      for text <- texts do
        assert_receive {:csms, :text, ^conn, received}
        assert received == text
        assert_receive {:station, ^station, {:text, received}}
        assert received == text
      end
    end

    # A CSMS may send a request before the station finished its handshake.
    test "from the CSMS wait until the station is ready" do
      greeting = Enum.map(1..20, &"hello #{&1}")
      %{station: station} = pair(proxy(FakeCsms.start(greeting: greeting)))

      for text <- greeting do
        assert_receive {:station, ^station, {:text, received}}
        assert received == text
      end
    end

    # OCPP-J 2.0.1 section 3.3: a Local Controller supports compression. A
    # repeated message shrinks a lot, and that must not look like an attack.
    test "pass with compression" do
      port = proxy(FakeCsms.start(compress: true))
      %{station: station, conn: conn, headers: headers} = pair(port, compress: true)
      assert headers["sec-websocket-extensions"] =~ "permessage-deflate"
      text = ~s([2,"1","NotifyReport",{"x":"#{String.duplicate("same ", 100_000)}"}])

      for _time <- 1..3 do
        FakeStation.send_text(station, text)
        assert_receive {:csms, :text, ^conn, ^text}
        FakeCsms.push(conn, text)
        assert_receive {:station, ^station, {:text, ^text}}
      end
    end

    # OCPP-J uses text frames only.
    test "in binary close the connection with 1003" do
      %{station: station} = pair(proxy(FakeCsms.start()))
      FakeStation.send_frame(station, {:binary, "[]"})
      assert_receive {:station, ^station, {:closed, 1003}}
    end

    test "above 1 MiB close the connection with 1009" do
      port = proxy(FakeCsms.start())

      for compress <- [false, true] do
        %{station: station, conn: conn} = pair(port, compress: compress)
        FakeStation.send_text(station, String.duplicate("a", 1_048_576))
        assert_receive {:csms, :text, ^conn, _text}
        FakeStation.send_text(station, String.duplicate("a", 1_048_577))
        assert_receive {:station, ^station, {:closed, 1009}}
      end
    end
  end

  describe "the end of a connection" do
    # OCPP 2.0.1 Part 4 section 6.3.
    test "at the CSMS closes the station with the same code" do
      port = proxy(FakeCsms.start())

      for code <- [1000, 1001, 4001] do
        %{station: station, conn: conn} = pair(port)
        FakeCsms.close(conn, code)
        assert_receive {:station, ^station, {:closed, ^code}}
      end
    end

    test "by a lost CSMS closes the station with 1001" do
      %{station: station, conn: conn} = pair(proxy(FakeCsms.start()))
      FakeCsms.drop(conn)
      assert_receive {:station, ^station, {:closed, 1001}}
    end

    # OCPP 2.0.1 Part 4 section 6.3.
    test "at the station closes the CSMS connection" do
      port = proxy(FakeCsms.start())

      %{station: station, conn: conn} = pair(port)
      FakeStation.send_frame(station, {:close, 1000, ""})
      assert_receive {:csms, :closed, ^conn, _reason}

      %{station: station, conn: conn} = pair(port)
      FakeStation.drop(station)
      assert_receive {:csms, :closed, ^conn, _reason}
    end

    test "leaves no session behind" do
      identity = identity()
      port = proxy(FakeCsms.start())
      %{station: station, conn: conn} = pair(port, path: "/#{identity}")
      assert [{session, _rank}] = Registry.lookup(OcppProxy.SessionRegistry, identity)
      monitor = Process.monitor(session)
      FakeStation.send_frame(station, {:close, 1000, ""})
      assert_receive {:csms, :closed, ^conn, _reason}
      assert_receive {:DOWN, ^monitor, :process, ^session, :normal}
    end

    test "by a crash of one session does not touch the others" do
      port = proxy(FakeCsms.start())
      identity = identity()
      %{station: broken} = pair(port, path: "/#{identity}")
      %{station: other, conn: conn} = pair(port)

      [{session, _rank}] = Registry.lookup(OcppProxy.SessionRegistry, identity)
      Process.exit(session, :kill)
      assert_receive {:station, ^broken, {:closed, 1011}}

      FakeStation.send_text(other, "still here")
      assert_receive {:csms, :text, ^conn, "still here"}
    end
  end

  describe "a silent station" do
    test "stays connected while it answers pings" do
      %{station: station, conn: conn} = pair(proxy(FakeCsms.start(), ping_interval: 30))
      refute_receive {:station, ^station, {:closed, _code}}, 300
      FakeStation.send_text(station, "hello")
      assert_receive {:csms, :text, ^conn, "hello"}
    end

    test "is closed when it does not answer pings" do
      %{station: station, conn: conn} =
        pair(proxy(FakeCsms.start(), ping_interval: 30), silent: true)

      assert_receive {:station, ^station, {:closed, _code}}
      assert_receive {:csms, :closed, ^conn, _reason}
    end
  end

  describe "a second connection of the same station" do
    test "replaces the first one after the CSMS accepts it" do
      path = "/#{identity()}"
      port = proxy(FakeCsms.start())
      %{station: first, conn: first_conn} = pair(port, path: path)
      %{station: second, conn: second_conn} = pair(port, path: path)

      assert_receive {:station, ^first, {:closed, 1000}}
      assert_receive {:csms, :closed, ^first_conn, _reason}
      FakeStation.send_text(second, "hello")
      assert_receive {:csms, :text, ^second_conn, "hello"}
    end

    # Anybody can claim an identity. Only the CSMS can check the password.
    test "leaves the first one alone when the CSMS refuses it" do
      path = "/#{identity()}"
      %{station: first, conn: conn} = pair(proxy(FakeCsms.start()), path: path)

      impostor = connect(proxy(FakeCsms.start(status: 401)), path: path)
      assert_receive {:station, ^impostor, {:refused, 401}}

      FakeStation.send_text(first, "hello")
      assert_receive {:csms, :text, ^conn, "hello"}
    end

    test "leaves exactly one when many arrive at once" do
      identity = identity()
      port = proxy(FakeCsms.start())
      stations = for _number <- 1..20, do: connect(port, path: "/#{identity}")
      for station <- stations, do: assert_receive({:station, ^station, {:open, _headers}})

      for _loser <- 1..19, do: assert_receive({:station, _station, {:closed, 1000}})
      refute_receive {:station, _station, {:closed, _code}}, 100
    end
  end

  describe "TLS" do
    @describetag :tmp_dir

    # OCPP 2.0.1 A00.FR.313 and A00.FR.318.
    test "works with RSA and ECDSA, from version 1.2", %{tmp_dir: dir} do
      csms = FakeCsms.start()

      for key <- [:rsa, :ecdsa], version <- [:"tlsv1.2", :"tlsv1.3"] do
        tls = Certificates.create(dir, key: key)
        port = proxy(csms, tls: %{cert_file: tls.cert, key_file: tls.key})
        pair(port, tls: [cacertfile: tls.ca, versions: [version]])
      end
    end

    test "offers the four cipher suites of A00.FR.318", %{tmp_dir: dir} do
      csms = FakeCsms.start()

      for {key, suites} <- [
            ecdsa: [~c"ECDHE-ECDSA-AES128-GCM-SHA256", ~c"ECDHE-ECDSA-AES256-GCM-SHA384"],
            rsa: [~c"AES128-GCM-SHA256", ~c"AES256-GCM-SHA384"]
          ],
          suite <- suites do
        tls = Certificates.create(dir, key: key)
        port = proxy(csms, tls: %{cert_file: tls.cert, key_file: tls.key})
        ciphers = [:ssl.str_to_suite(suite)]
        pair(port, tls: [cacertfile: tls.ca, versions: [:"tlsv1.2"], ciphers: ciphers])
      end
    end

    test "refuses TLS 1.1", %{tmp_dir: dir} do
      tls = Certificates.create(dir, key: :rsa)
      port = proxy(FakeCsms.start(), tls: %{cert_file: tls.cert, key_file: tls.key})

      assert {:error, {:tls_alert, {:protocol_version, _text}}} =
               :ssl.connect(~c"localhost", port, versions: [:"tlsv1.1"], verify: :verify_none)
    end
  end
end
