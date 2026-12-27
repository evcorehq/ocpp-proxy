defmodule OcppProxy.Migrations do
  @moduledoc """
  The tables of the proxy. The program creates them when it starts. Their names
  begin with `ocpp_proxy_`, so another program can share the database.
  """

  alias OcppProxy.Repo

  @migrations [{1, __MODULE__.CreateMessages}, {2, __MODULE__.CreateStore}]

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

  defmodule CreateStore do
    @moduledoc false

    use Ecto.Migration

    def change do
      create table(:ocpp_proxy_stations, primary_key: false) do
        add :identity, :text, primary_key: true
        add :subprotocol, :text, null: false
        add :login_salt, :binary, null: false
        add :login_hash, :binary, null: false
        add :accepted_at, :timestamptz, null: false
      end

      create table(:ocpp_proxy_cards, primary_key: false) do
        add :card, :text, primary_key: true
        add :expires_at, :timestamptz
        add :accepted_at, :timestamptz, null: false
      end

      create index(:ocpp_proxy_cards, [:accepted_at])

      create table(:ocpp_proxy_transactions, primary_key: false) do
        add :key, :uuid, primary_key: true
        add :station_identity, :text, null: false
        add :start_ids, {:array, :text}, null: false
        add :station_id, :bigint
        add :system_ids, :map, null: false
        add :start_payload, :map
        add :updated_at, :timestamptz, null: false
      end

      create index(:ocpp_proxy_transactions, [:station_identity, :updated_at])
      create index(:ocpp_proxy_transactions, [:updated_at])

      create table(:ocpp_proxy_kept_messages, primary_key: false) do
        add :key, :uuid, primary_key: true
        add :position, :bigserial, null: false
        add :station_identity, :text, null: false
        add :action, :text, null: false
        add :frame, :text, null: false
        add :kept_at, :timestamptz, null: false
        # Why the main CSMS never took the message. NULL while it waits.
        add :problem, :text
      end

      create index(:ocpp_proxy_kept_messages, [:station_identity, :position])
    end
  end
end
