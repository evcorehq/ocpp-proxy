defmodule OcppProxy.SettingsTest do
  use ExUnit.Case, async: true

  alias OcppProxy.Settings

  @required %{
    "OCPP_PROXY_MAIN_URL" => "wss://csms.example.com/ocpp",
    "OCPP_PROXY_DATABASE_URL" => "postgres://proxy:secret@localhost/proxy"
  }

  defp load(extra), do: Settings.load(Map.merge(@required, extra))

  test "uses the documented defaults" do
    assert {:ok, settings} = Settings.load(@required)

    assert settings.main_url == "wss://csms.example.com/ocpp"
    assert settings.database_url == "postgres://proxy:secret@localhost/proxy"
    assert settings.listen_address == {:any, 9000}
    assert settings.admin_address == {{127, 0, 0, 1}, 9090}
    assert settings.tls_cert_file == nil
    assert settings.tls_key_file == nil
    assert settings.main_ca_file == nil
    assert settings.log_retention_days == 90
    assert settings.log_level == :info
  end

  test "reports every problem in one answer" do
    env = %{
      "OCPP_PROXY_LISTEN_ADDRESS" => "9000",
      "OCPP_PROXY_LOG_RETENTION_DAYS" => "0"
    }

    assert Settings.load(env) ==
             {:error,
              [
                "OCPP_PROXY_MAIN_URL is required",
                "OCPP_PROXY_DATABASE_URL is required",
                "OCPP_PROXY_LISTEN_ADDRESS: use IP:PORT or :PORT, for example :9000",
                "OCPP_PROXY_LOG_RETENTION_DAYS: use a whole number of days, 1 or more"
              ]}
  end

  test "treats an empty value as not set" do
    assert {:error, ["OCPP_PROXY_MAIN_URL is required"]} = load(%{"OCPP_PROXY_MAIN_URL" => ""})
    assert {:ok, %{log_level: :info}} = load(%{"OCPP_PROXY_LOG_LEVEL" => ""})
  end

  describe "OCPP_PROXY_MAIN_URL" do
    for url <- ["ws://csms:9000", "wss://csms/ocpp/", "ws://[::1]:9000/ocpp"] do
      test "accepts #{url}" do
        assert {:ok, %{main_url: unquote(url)}} = load(%{"OCPP_PROXY_MAIN_URL" => unquote(url)})
      end
    end

    # The station identity is added to the end of the path (OCPP-J 1.6
    # section 3.1.1), so a query or a fragment has no place in the URL. The
    # login comes from the station, never from the URL.
    for url <- [
          "http://csms/ocpp",
          "csms:9000",
          "wss://",
          "not a url",
          "wss://csms/ocpp?tenant=1",
          "wss://csms/ocpp#top",
          "wss://user:secret@csms/ocpp"
        ] do
      test "refuses #{url}" do
        assert {:error, [error]} = load(%{"OCPP_PROXY_MAIN_URL" => unquote(url)})
        assert error =~ "OCPP_PROXY_MAIN_URL: use a ws:// or wss:// URL"
        refute error =~ "secret"
      end
    end
  end

  describe "OCPP_PROXY_DATABASE_URL" do
    test "accepts both names of the PostgreSQL scheme" do
      for url <- ["postgres://u:p@db/proxy", "postgresql://u:p@db:5432/proxy"] do
        assert {:ok, %{database_url: ^url}} = load(%{"OCPP_PROXY_DATABASE_URL" => url})
      end
    end

    # The names of the modes come from PostgreSQL. A mode that does not check
    # the certificate is not allowed.
    test "knows sslmode" do
      url = "postgres://u:p@db/proxy"

      for {mode, options} <- [
            {"", [url: url, ssl: false]},
            {"?sslmode=disable", [url: url, ssl: false]},
            {"?sslmode=verify-full", [url: url, ssl: true]},
            {"?sslmode=verify-full&pool_size=9", [url: url <> "?pool_size=9", ssl: true]}
          ] do
        assert {:ok, settings} = load(%{"OCPP_PROXY_DATABASE_URL" => url <> mode})
        assert Settings.database_options(settings) == options
      end

      assert load(%{"OCPP_PROXY_DATABASE_URL" => url <> "?sslmode=require"}) ==
               {:error, ["OCPP_PROXY_DATABASE_URL: use sslmode=disable or sslmode=verify-full"]}
    end

    test "refuses other URLs without repeating the password" do
      for url <- ["mysql://u:secret@db/proxy", "postgres://u:secret@db", "secret"] do
        assert {:error, [error]} = load(%{"OCPP_PROXY_DATABASE_URL" => url})
        assert error == "OCPP_PROXY_DATABASE_URL: use postgres://USER:PASSWORD@HOST:PORT/DATABASE"
      end
    end
  end

  describe "addresses" do
    test "accepts IPv4, IPv6 and all interfaces" do
      for {text, address} <- [
            {":80", {:any, 80}},
            {"10.0.0.1:9001", {{10, 0, 0, 1}, 9001}},
            {"[::1]:9002", {{0, 0, 0, 0, 0, 0, 0, 1}, 9002}}
          ] do
        assert {:ok, %{listen_address: ^address}} = load(%{"OCPP_PROXY_LISTEN_ADDRESS" => text})
        assert {:ok, %{admin_address: ^address}} = load(%{"OCPP_PROXY_ADMIN_ADDRESS" => text})
      end
    end

    test "refuses a bad port or host" do
      for text <- [":0", ":65536", ":x", ":", "localhost:9000", "::1:9000", "1.2.3.4", "[::1]"] do
        assert {:error, ["OCPP_PROXY_ADMIN_ADDRESS: use IP:PORT or :PORT" <> _]} =
                 load(%{"OCPP_PROXY_ADMIN_ADDRESS" => text})
      end
    end
  end

  test "asks for the certificate and the key together" do
    message = "set OCPP_PROXY_TLS_CERT_FILE and OCPP_PROXY_TLS_KEY_FILE together, or neither"

    assert load(%{"OCPP_PROXY_TLS_CERT_FILE" => "cert.pem"}) == {:error, [message]}
    assert load(%{"OCPP_PROXY_TLS_KEY_FILE" => "key.pem"}) == {:error, [message]}
  end

  test "refuses a retention time that is not a positive whole number" do
    for days <- ["-1", "0", "1.5", "7d", "all"] do
      assert {:error, ["OCPP_PROXY_LOG_RETENTION_DAYS" <> _]} =
               load(%{"OCPP_PROXY_LOG_RETENTION_DAYS" => days})
    end
  end

  test "reads the log level" do
    for level <- [:debug, :info, :warning, :error] do
      assert {:ok, %{log_level: ^level}} = load(%{"OCPP_PROXY_LOG_LEVEL" => to_string(level)})
    end

    assert load(%{"OCPP_PROXY_LOG_LEVEL" => "loud"}) ==
             {:error, ["OCPP_PROXY_LOG_LEVEL: use debug, info, warning or error"]}
  end

  test "hides the database URL when the settings are printed" do
    {:ok, settings} = Settings.load(@required)
    refute inspect(settings) =~ "secret"
  end
end
