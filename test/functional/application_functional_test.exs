defmodule OcppProxy.ApplicationFunctionalTest do
  use ExUnit.Case, async: true

  # Runs the program in its own Erlang VM, because a bad setting ends the VM.
  defp run(env) do
    ebins = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin"))
    paths = Enum.flat_map(ebins, &["-pa", &1])

    code = """
    Application.put_env(:ocpp_proxy, :start_services, true)
    {:ok, _} = Application.ensure_all_started(:ocpp_proxy)
    port = String.to_integer(System.fetch_env!("PORT"))
    {:ok, _socket} = :gen_tcp.connect(~c"localhost", port, [])
    IO.puts("listening")
    """

    System.cmd("elixir", paths ++ ["-e", code], env: env, stderr_to_stdout: true)
  end

  test "prints every bad setting and exits with code 2" do
    {output, status} = run([{"OCPP_PROXY_MAIN_URL", nil}, {"OCPP_PROXY_DATABASE_URL", nil}])

    assert status == 2
    assert output =~ "ocpp-proxy cannot start:\n"
    assert output =~ "- OCPP_PROXY_MAIN_URL is required\n"
    assert output =~ "- OCPP_PROXY_DATABASE_URL is required\n"
    refute output =~ "listening"
  end

  test "listens for stations with good settings" do
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)

    {output, status} =
      run([
        {"OCPP_PROXY_MAIN_URL", "ws://localhost:9999/ocpp"},
        {"OCPP_PROXY_DATABASE_URL", "postgres://u:p@localhost/proxy"},
        {"OCPP_PROXY_LISTEN_ADDRESS", "127.0.0.1:#{port}"},
        {"OCPP_PROXY_ADMIN_ADDRESS", "127.0.0.1:#{port + 1}"},
        {"PORT", to_string(port)}
      ])

    assert {output =~ "listening", status} == {true, 0}
  end
end
