defmodule OcppProxy.SystemTest do
  use ExUnit.Case, async: true

  alias OcppProxy.System

  @moduletag :tmp_dir

  defp load(systems, dir) do
    path = Path.join(dir, "systems.json")
    File.write!(path, JSON.encode!(%{"systems" => systems}))
    System.load(path)
  end

  test "reads the systems in their order", %{tmp_dir: dir} do
    ca = Path.join(dir, "ca.pem")
    File.write!(ca, "")

    assert {:ok, [support, viewer]} =
             load(
               [
                 %{
                   "name" => "support",
                   "url" => "wss://support.example.com/ocpp",
                   "caFile" => ca,
                   "password" => "secret",
                   "commands" => ["Reset"],
                   "takeover" => true
                 },
                 %{"name" => "viewer", "url" => "ws://viewer"}
               ],
               dir
             )

    assert %System{name: "support", ca_file: ^ca, commands: ["Reset"], takeover: true} = support
    assert %System{name: "viewer", commands: [], takeover: false, password: nil} = viewer
    refute inspect(support) =~ "secret"
  end

  test "names what is wrong", %{tmp_dir: dir} do
    good = %{"name" => "a", "url" => "ws://a"}

    for {change, problem} <- [
          {%{"name" => "main"}, "reserved"},
          {%{"name" => "A b"}, "use a-z"},
          {%{"url" => "http://a"}, "use a ws://"},
          {%{"url" => 7}, "use a ws://"},
          {%{"commands" => ["Rset"]}, ~s(no command "Rset")},
          {%{"commands" => "some"}, "commands has a wrong value"},
          {%{"takeover" => "yes"}, "takeover has a wrong value"},
          {%{"caFile" => "/none"}, "cannot read /none"},
          {%{"Url" => "ws://a"}, ~s("Url" is not a setting)}
        ] do
      assert {:error, text} = load([Map.merge(good, change)], dir)
      assert text =~ problem
    end

    assert {:error, "two systems" <> _rest} = load([good, good], dir)
    assert {:error, "each system needs" <> _rest} = load([%{"name" => "a"}], dir)
  end

  test "refuses a file that is not there or is not a list", %{tmp_dir: dir} do
    assert {:error, "cannot read" <> _rest} = System.load(Path.join(dir, "none"))
    path = Path.join(dir, "systems.json")

    for text <- ["", "[]", ~s({"systems":{}})] do
      File.write!(path, text)
      assert {:error, text} = System.load(path)
      assert text =~ "must hold a JSON object"
    end
  end
end
