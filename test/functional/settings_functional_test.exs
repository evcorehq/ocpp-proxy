defmodule OcppProxy.SettingsFunctionalTest do
  use ExUnit.Case, async: true

  alias OcppProxy.Settings

  @required %{
    "OCPP_PROXY_MAIN_URL" => "wss://csms.example.com/ocpp",
    "OCPP_PROXY_DATABASE_URL" => "postgres://proxy:secret@localhost/proxy"
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    file = Path.join(dir, "some.pem")
    File.write!(file, "pem")
    %{pem: file, missing: Path.join(dir, "missing.pem")}
  end

  test "accepts a certificate with its key", %{pem: file} do
    env =
      Map.merge(@required, %{
        "OCPP_PROXY_TLS_CERT_FILE" => file,
        "OCPP_PROXY_TLS_KEY_FILE" => file
      })

    assert {:ok, %Settings{tls_cert_file: ^file, tls_key_file: ^file}} = Settings.load(env)
  end

  test "accepts a CA file for the main CSMS", %{pem: file} do
    env = Map.put(@required, "OCPP_PROXY_MAIN_CA_FILE", file)
    assert {:ok, %Settings{main_ca_file: ^file}} = Settings.load(env)
  end

  test "names each file that it cannot read", %{missing: missing} do
    env =
      Map.merge(@required, %{
        "OCPP_PROXY_TLS_CERT_FILE" => missing,
        "OCPP_PROXY_TLS_KEY_FILE" => missing,
        "OCPP_PROXY_MAIN_CA_FILE" => missing
      })

    assert {:error, errors} = Settings.load(env)

    assert errors == [
             "OCPP_PROXY_TLS_CERT_FILE: cannot read #{missing}: no such file or directory",
             "OCPP_PROXY_TLS_KEY_FILE: cannot read #{missing}: no such file or directory",
             "OCPP_PROXY_MAIN_CA_FILE: cannot read #{missing}: no such file or directory"
           ]
  end
end
