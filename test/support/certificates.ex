defmodule OcppProxy.Test.Certificates do
  @moduledoc "Makes a test CA and a server certificate, as PEM files."

  require Record

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/public_key.hrl")
  )

  @key_usage {2, 5, 29, 15}
  @subject_alt_name {2, 5, 29, 17}

  @type files :: %{cert: Path.t(), key: Path.t(), ca: Path.t()}

  @doc """
  Writes a chain below `dir`. Options: `:key` (`:rsa` or `:ecdsa`), `:host`
  (the DNS name in the certificate) and `:validity` (`{from, to}` dates).
  """
  @spec create(Path.t(), keyword()) :: files()
  def create(dir, opts \\ []) do
    host = Keyword.get(opts, :host, "localhost")
    key = key(Keyword.get(opts, :key, :ecdsa))
    names = extension(extnID: @subject_alt_name, extnValue: [dNSName: to_charlist(host)])

    # An RSA key exchange needs the usage keyEncipherment.
    usage =
      extension(
        extnID: @key_usage,
        extnValue: [:digitalSignature, :keyEncipherment],
        critical: true
      )

    peer =
      [key: key, digest: :sha256, extensions: [names, usage]] ++ Keyword.take(opts, [:validity])

    chain = %{root: [key: key, digest: :sha256], intermediates: [], peer: peer}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    {key_type, key_der} = server[:key]
    base = Path.join(dir, Integer.to_string(System.unique_integer([:positive])))

    %{
      cert: write("#{base}-cert.pem", [{:Certificate, server[:cert]}]),
      key: write("#{base}-key.pem", [{key_type, key_der}]),
      ca: write("#{base}-ca.pem", Enum.map(client[:cacerts], &{:Certificate, &1}))
    }
  end

  defp key(:rsa), do: {:rsa, 2048, 65_537}
  defp key(:ecdsa), do: {:namedCurve, :secp256r1}

  defp write(path, entries) do
    entries = Enum.map(entries, fn {type, der} -> {type, der, :not_encrypted} end)
    File.write!(path, :public_key.pem_encode(entries))
    path
  end
end
