defmodule OcppProxy.MessageLog.Entry do
  @moduledoc "One row of the message log: one message from a sender to a receiver."

  use Ecto.Schema

  alias OCPPJ.Envelope
  alias OcppProxy.MessageLog.Redact

  @type t :: %{
          session_id: String.t(),
          sequence: pos_integer(),
          station_identity: String.t(),
          sender: String.t(),
          receiver: String.t(),
          subprotocol: String.t() | nil,
          frame: binary(),
          recorded_at: DateTime.t()
        }

  schema "ocpp_proxy_messages" do
    field :session_id, Ecto.UUID
    field :sequence, :integer
    field :station_identity, :string
    field :sender, :string
    field :receiver, :string
    field :subprotocol, :string
    field :type, :string
    field :message_id, :string
    field :action, :string
    field :frame, :string
    field :parsed, :boolean
    field :recorded_at, :utc_datetime_usec
  end

  @doc "The row for a message, without passwords."
  @spec row(t()) :: map()
  def row(entry) do
    envelope = Envelope.parse(entry.frame)

    entry
    |> Map.merge(describe(envelope))
    |> Map.put(:frame, Redact.frame(entry.frame, envelope))
    |> Map.new(fn {field, value} -> {field, storable(value)} end)
  end

  defp describe({:ok, envelope}) do
    %{
      parsed: true,
      type: Atom.to_string(envelope.type),
      message_id: envelope.id,
      action: envelope.action
    }
  end

  defp describe({:error, _reason}), do: %{parsed: false, type: nil, message_id: nil, action: nil}

  # PostgreSQL stores no NUL character in a text.
  defp storable(text) when is_binary(text), do: String.replace(text, "\0", "\uFFFD")
  defp storable(value), do: value
end
