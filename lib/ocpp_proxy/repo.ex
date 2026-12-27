defmodule OcppProxy.Repo do
  @moduledoc "The connection to PostgreSQL."

  use Ecto.Repo, otp_app: :ocpp_proxy, adapter: Ecto.Adapters.Postgres
end
