defmodule OcppProxy.Actions do
  @moduledoc """
  What the proxy knows about the actions of OCPP. It reads the content of these
  few and forwards every other one as it arrived.

  The two families are `:v16` (OCPP 1.6) and `:v2` (OCPP 2.0.1 and 2.1).
  """

  @type family :: :v16 | :v2

  # The answer is a decision or a secret of one CSMS, so only the system in
  # control gets the question.
  @decisions ~w(
    Authorize SignCertificate Get15118EVCertificate GetCertificateStatus
    GetCertificateChainStatus VatNumberValidation
  )

  # Reports that a station sends because a system asked for them. Their answer
  # has no required field in any version.
  @reports ~w(
    NotifyCustomerInformation NotifyDisplayMessages NotifyMonitoringReport
    NotifyReport ReportChargingProfiles ReportDERControl
  )

  @doc "The family of a subprotocol, or `nil` for one that the proxy does not know."
  @spec family(String.t() | nil) :: family() | nil
  def family("ocpp1.6"), do: :v16
  def family("ocpp2.0.1"), do: :v2
  def family("ocpp2.1"), do: :v2
  def family(_subprotocol), do: nil

  @doc "Tells whether every system gets a copy of the request."
  @spec copied?(String.t()) :: boolean()
  def copied?(action), do: action not in @decisions

  @doc "Tells whether a system asked for this report."
  @spec report?(String.t()) :: boolean()
  def report?(action), do: action in @reports

  @doc """
  Tells whether the main CSMS must get the request later when it is down now:
  the transaction messages (OCPP 1.6 section 3.7, OCPP 2.0.1 E04) and the
  security events (OCPP 2.0.1 A04, Security Whitepaper).
  """
  @spec keep?(family(), String.t(), map()) :: boolean()
  def keep?(_family, "SecurityEventNotification", _payload), do: true
  def keep?(:v16, "StartTransaction", _payload), do: true
  def keep?(:v16, "StopTransaction", _payload), do: true
  def keep?(:v16, "MeterValues", payload), do: is_map_key(payload, "transactionId")
  def keep?(:v2, "TransactionEvent", _payload), do: true
  def keep?(_family, _action, _payload), do: false

  @doc """
  The transaction id in an OCPP 1.6 request. In OCPP 2.x the station makes the
  id, so it is the same for every system.
  """
  @spec transaction_id(family(), String.t(), map()) :: integer() | nil
  def transaction_id(:v16, action, %{"transactionId" => id})
      when action in ["MeterValues", "StopTransaction", "RemoteStopTransaction"] and
             is_integer(id),
      do: id

  def transaction_id(:v16, "SetChargingProfile", %{
        "csChargingProfiles" => %{"transactionId" => id}
      })
      when is_integer(id),
      do: id

  def transaction_id(_family, _action, _payload), do: nil

  # A quote inside a JSON text has a backslash before it, so this pattern
  # matches a field and never the content of a text.
  @transaction_id ~r/("transactionId"\s*:\s*)-?[0-9]+/

  @doc "Puts another transaction id in a message that has one. The rest of the text stays."
  @spec replace_transaction_id(binary(), integer()) :: binary()
  def replace_transaction_id(text, id) do
    Regex.replace(@transaction_id, text, fn _all, field -> "#{field}#{id}" end, global: false)
  end

  @doc "The card in a request, as the text under which the proxy remembers it."
  @spec card(family(), map()) :: String.t() | nil
  # OCPP 1.6 section 7.28: an idTag does not depend on upper or lower case.
  def card(:v16, %{"idTag" => tag}) when is_binary(tag), do: String.downcase(tag)

  def card(:v2, %{"idToken" => %{"idToken" => token, "type" => type}})
      when is_binary(token) and is_binary(type),
      do: "#{type}:#{String.downcase(token)}"

  def card(_family, _payload), do: nil

  @doc "What a CSMS says about a card in its answer: accepted, until when, or not."
  @spec verdict(family(), map()) ::
          {:accepted, expiry :: DateTime.t() | nil} | :refused | nil
  def verdict(:v16, %{"idTagInfo" => %{"status" => status} = info}),
    do: verdict(status, info["expiryDate"])

  def verdict(:v2, %{"idTokenInfo" => %{"status" => status} = info}),
    do: verdict(status, info["cacheExpiryDateTime"])

  def verdict("Accepted", nil), do: {:accepted, nil}

  def verdict("Accepted", expiry) when is_binary(expiry) do
    case DateTime.from_iso8601(expiry) do
      {:ok, time, _offset} -> {:accepted, time}
      # A time that nobody can read is no reason to trust the card longer.
      {:error, _reason} -> :refused
    end
  end

  # The card is good, but it charges somewhere else already.
  def verdict("ConcurrentTx", _expiry), do: nil
  def verdict(status, _expiry) when is_binary(status), do: :refused
  def verdict(_family, _payload), do: nil
end
