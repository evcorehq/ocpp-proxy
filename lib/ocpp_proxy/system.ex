defmodule OcppProxy.System do
  @moduledoc """
  A CSMS or another platform that the proxy connects a station to, next to the
  main CSMS.

  `load/1` reads the list from a JSON file:

      {
        "systems": [
          {
            "name": "support",
            "url": "wss://support.example.com/ocpp",
            "caFile": "/etc/ocpp-proxy/support-ca.pem",
            "password": "a password of 16 to 40 characters",
            "commands": ["RemoteStopTransaction", "Reset"],
            "takeover": true
          }
        ]
      }

  Only `name` and `url` are required. Without `commands` the system only
  watches. `"commands": "all"` allows every command.
  """

  alias OCPPJ.Actions

  @type t :: %__MODULE__{
          name: String.t(),
          url: String.t(),
          ca_file: Path.t() | nil,
          password: String.t() | nil,
          commands: :all | [String.t()],
          takeover: boolean()
        }

  @derive {Inspect, except: [:password]}
  @enforce_keys [:name, :url]
  defstruct [:name, :url, :ca_file, :password, commands: [], takeover: false]

  @fields %{
    "name" => :name,
    "url" => :url,
    "caFile" => :ca_file,
    "password" => :password,
    "commands" => :commands,
    "takeover" => :takeover
  }

  # These names have a meaning in the message log.
  @reserved ["main", "station", "proxy"]

  @doc "Reads the systems from a file. The order of the file is the order of takeover."
  @spec load(Path.t()) :: {:ok, [t()]} | {:error, String.t()}
  def load(path) do
    with {:ok, text} <- read(path),
         {:ok, %{"systems" => systems}} when is_list(systems) <- JSON.decode(text),
         {:ok, systems} <- systems(systems) do
      {:ok, systems}
    else
      {:error, problem} when is_binary(problem) -> {:error, problem}
      _other -> {:error, "#{path} must hold a JSON object with the list \"systems\""}
    end
  end

  defp read(path) do
    with {:error, reason} <- File.read(path) do
      {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp systems(list) do
    systems = Enum.map(list, &system/1)
    problems = for {:error, problem} <- systems, do: problem
    names = for {:ok, system} <- systems, do: system.name

    cond do
      problems != [] -> {:error, Enum.join(problems, "; ")}
      names != Enum.uniq(names) -> {:error, "two systems have the same name"}
      true -> {:ok, for({:ok, system} <- systems, do: system)}
    end
  end

  defp system(%{"name" => name, "url" => _url} = fields) when is_binary(name) do
    problems =
      for {field, value} <- Enum.sort(fields), problem = problem(field, value) do
        "system #{inspect(name)}: #{problem}"
      end

    if problems == [] do
      {:ok, struct!(__MODULE__, Map.new(fields, fn {name, value} -> {@fields[name], value} end))}
    else
      {:error, Enum.join(problems, "; ")}
    end
  end

  defp system(_other), do: {:error, "each system needs a \"name\" and a \"url\""}

  defp problem("name", name) do
    cond do
      name in @reserved -> "the name is reserved"
      not String.match?(name, ~r/\A[a-z0-9][a-z0-9-]{0,49}\z/) -> "use a-z, 0-9 and - in the name"
      true -> nil
    end
  end

  defp problem("url", url) do
    case check_url(url) do
      :ok -> nil
      {:error, problem} -> "url: #{problem}"
    end
  end

  defp problem("caFile", path) when is_binary(path) do
    unless File.regular?(path), do: "cannot read #{path}"
  end

  defp problem("password", password) when is_binary(password) and password != "", do: nil
  defp problem("takeover", takeover) when is_boolean(takeover), do: nil
  defp problem("commands", "all"), do: nil

  defp problem("commands", commands) when is_list(commands) do
    case Enum.reject(commands, &Actions.known?/1) do
      [] -> nil
      unknown -> "OCPP has no command #{Enum.map_join(unknown, ", ", &inspect/1)}"
    end
  end

  defp problem(field, _value) when is_map_key(@fields, field), do: "#{field} has a wrong value"
  defp problem(field, _value), do: "#{inspect(field)} is not a setting"

  @doc """
  Checks the URL of a CSMS. The proxy adds the station identity to the end of
  the path (OCPP-J 1.6 section 3.1.1), so the URL holds no query and no
  fragment. The login has its own place, so the URL holds no user either.
  """
  @spec check_url(term()) :: :ok | {:error, String.t()}
  def check_url(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["ws", "wss"] and host not in [nil, ""] ->
        :ok

      _other ->
        {:error, "use a ws:// or wss:// URL without user, query or fragment"}
    end
  end

  def check_url(_url), do: {:error, "use a ws:// or wss:// URL without user, query or fragment"}
end
