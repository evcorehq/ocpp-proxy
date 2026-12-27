defmodule OcppProxy.Migrations do
  @moduledoc """
  The tables of the proxy. The program creates them when it starts. Their names
  begin with `ocpp_proxy_`, so another program can share the database.
  """

  alias OcppProxy.Repo

  @migrations [{1, __MODULE__.CreateMessages}]

  @doc "Brings the tables up to date. It raises when the database is not there."
  @spec run() :: :ok
  def run do
    _versions = Ecto.Migrator.run(Repo, @migrations, :up, all: true, log: false)
    :ok
  end

  defmodule CreateMessages do
    @moduledoc false

    use Ecto.Migration

    def change do
      create table(:ocpp_proxy_messages) do
        add :session_id, :uuid, null: false
        add :sequence, :bigint, null: false
        add :station_identity, :text, null: false
        add :sender, :text, null: false
        add :receiver, :text, null: false
        add :subprotocol, :text
        add :type, :text
        add :message_id, :text
        add :action, :text
        add :frame, :text, null: false
        add :parsed, :boolean, null: false
        add :recorded_at, :timestamptz, null: false
      end

      create unique_index(:ocpp_proxy_messages, [:session_id, :sequence])
      create index(:ocpp_proxy_messages, [:station_identity, :recorded_at])
      create index(:ocpp_proxy_messages, [:recorded_at])
    end
  end
end
