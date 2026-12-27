# Measures how many stations one ocpp-proxy holds, and the delay that it adds.
#
#   mix run --no-start bench/load.exs csms PORT
#     Runs a CSMS that answers every call at once.
#
#   mix run --no-start bench/load.exs stations URL COUNT [PID]
#     Connects COUNT stations. Each one sends a MeterValues call every 10
#     seconds, for 30 seconds. PID is the proxy, to show its memory and CPU time.
#
# Run the stations once with the URL of the CSMS and once with the URL of the
# proxy. The difference is the delay of the proxy.
#
# The script has two programs, because one Erlang VM that plays both sides
# would measure itself.

defmodule Bench.Endpoint do
  @moduledoc false
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn
    |> Plug.Conn.put_resp_header("sec-websocket-protocol", "ocpp1.6")
    |> WebSockAdapter.upgrade(Bench.Csms, nil, timeout: :infinity)
  end
end

defmodule Bench.Csms do
  @moduledoc false
  @behaviour WebSock

  @impl WebSock
  def init(state), do: {:ok, state}

  @impl WebSock
  def handle_in({text, opcode: :text}, state) do
    [2, id | _rest] = JSON.decode!(text)
    {:push, {:text, ~s([3,"#{id}",{}])}, state}
  end

  @impl WebSock
  def handle_info(_message, state), do: {:ok, state}
end

defmodule Bench.Station do
  @moduledoc false
  alias Mint.WebSocket

  @interval 10_000
  @calls 3
  @values Enum.map_join(1..4, ",", fn phase ->
            ~s({"value":"23#{phase}.4","context":"Sample.Periodic","measurand":"Voltage","phase":"L1","unit":"V"})
          end)

  # Connects, tells `parent`, and after `:go` measures the calls in microseconds.
  def run(parent, uri, number) do
    path = "#{uri.path}/BENCH#{number}"

    {:ok, conn} = Mint.HTTP.connect(:http, uri.host, uri.port, protocols: [:http1])

    {:ok, conn, ref} =
      WebSocket.upgrade(:ws, conn, path, [{"sec-websocket-protocol", "ocpp1.6"}])

    {conn, status, headers} = answer(conn, ref, %{})
    {:ok, conn, websocket} = WebSocket.new(conn, ref, status, headers)
    send(parent, {:connected, self()})

    receive do
      :go -> :ok
    end

    Process.sleep(:rand.uniform(@interval))
    send(parent, {:times, measure(conn, ref, websocket, @calls, [])})
  end

  defp answer(conn, ref, seen) do
    receive do
      message ->
        {:ok, conn, parts} = WebSocket.stream(conn, message)
        seen = for {name, ^ref, value} <- parts, into: seen, do: {name, value}

        if Map.has_key?(seen, :headers),
          do: {conn, seen.status, seen.headers},
          else: answer(conn, ref, seen)
    end
  end

  defp measure(_conn, _ref, _websocket, 0, times), do: times

  defp measure(conn, ref, websocket, left, times) do
    text =
      ~s([2,"#{left}","MeterValues",{"connectorId":1,"meterValue":[{"timestamp":"2027-01-01T00:00:00Z","sampledValue":[#{@values}]}]}])

    {:ok, websocket, data} = WebSocket.encode(websocket, {:text, text})
    start = System.monotonic_time(:microsecond)
    {:ok, conn} = WebSocket.stream_request_body(conn, ref, data)
    {conn, websocket} = result(conn, ref, websocket)
    time = System.monotonic_time(:microsecond) - start
    if left > 1, do: Process.sleep(@interval)
    measure(conn, ref, websocket, left - 1, [time | times])
  end

  # Pings may come first; the CSMS of this script needs no pong.
  defp result(conn, ref, websocket) do
    receive do
      message ->
        {:ok, conn, parts} = WebSocket.stream(conn, message)
        data = for {:data, ^ref, data} <- parts, into: "", do: data
        {:ok, websocket, frames} = WebSocket.decode(websocket, data)

        if List.keymember?(frames, :text, 0),
          do: {conn, websocket},
          else: result(conn, ref, websocket)
    end
  end
end

defmodule Bench do
  @moduledoc false
  def main(["csms", port]) do
    options = [
      plug: Bench.Endpoint,
      port: String.to_integer(port),
      ip: :loopback,
      thousand_island_options: [num_connections: :infinity]
    ]

    {:ok, _pid} = Bandit.start_link(options)
    Process.sleep(:infinity)
  end

  def main(["stations", url, count | pid]) do
    count = String.to_integer(count)
    uri = URI.parse(url)
    parent = self()
    before = usage(pid)

    # At most 200 stations open their connection at the same time.
    {connecting, stations} =
      :timer.tc(fn ->
        1..count
        |> Enum.chunk_every(200)
        |> Enum.flat_map(fn numbers ->
          for(number <- numbers, do: spawn_link(Bench.Station, :run, [parent, uri, number]))
          |> Enum.map(fn station ->
            receive do
              {:connected, ^station} -> station
            end
          end)
        end)
      end)

    connected = usage(pid)
    Enum.each(stations, &send(&1, :go))

    times =
      stations
      |> Enum.flat_map(fn _station ->
        receive do
          {:times, times} -> times
        end
      end)
      |> Enum.sort()

    finished = usage(pid)
    IO.puts("stations            #{count}, connected in #{round(connecting / 1000)} ms")

    for part <- [50, 95, 99, 100],
        do: IO.puts("answer, #{part}%        #{percentile(times, part)} ms")

    if pid != [] do
      IO.puts(
        "memory              #{div(before.kb, 1024)} MB before, #{div(finished.kb, 1024)} MB at the end"
      )

      IO.puts("memory per station  #{div(finished.kb - before.kb, count)} KB")
      IO.puts("CPU to connect      #{connected.seconds - before.seconds} s")
      IO.puts("CPU for the calls   #{finished.seconds - connected.seconds} s")
    end
  end

  def main(_other) do
    IO.puts(:stderr, "usage: load.exs csms PORT | stations URL COUNT [PID]")
    System.halt(2)
  end

  defp percentile(times, part) do
    index = max(ceil(length(times) * part / 100) - 1, 0)
    Float.round(Enum.at(times, index) / 1000, 1)
  end

  # The memory and the CPU time of a process.
  defp usage([]), do: nil

  defp usage([pid]) do
    {text, 0} = System.cmd("ps", ["-o", "rss=,time=", "-p", pid])
    [kb, time] = String.split(text)
    [hours, minutes, seconds] = time |> String.split(":") |> Enum.map(&String.to_integer/1)
    %{kb: String.to_integer(kb), seconds: hours * 3600 + minutes * 60 + seconds}
  end
end

Enum.each([:bandit, :mint_web_socket], &Application.ensure_all_started/1)
Bench.main(System.argv())
