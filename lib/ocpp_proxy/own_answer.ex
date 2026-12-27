defmodule OcppProxy.OwnAnswer do
  @moduledoc """
  The answers that the proxy gives a station when no CSMS can answer.

  It confirms what the station reports and refuses what needs a CSMS.
  """

  alias OCPPJ.Envelope
  alias OcppProxy.Actions

  @type context :: %{
          family: Actions.family(),
          accept_card?: boolean(),
          transaction_id: integer() | nil,
          interval: pos_integer(),
          time: DateTime.t()
        }

  # The requests of a station whose answer has no required field.
  @confirmed ~w(
    BatterySwap ClearedChargingLimit ClosePeriodicEventStream DiagnosticsStatusNotification
    FirmwareStatusNotification LogStatusNotification MeterValues NotifyChargingLimit
    NotifyCustomerInformation NotifyDERAlarm NotifyDERStartStop NotifyDisplayMessages NotifyEvent
    NotifyMonitoringReport NotifyPriorityCharging NotifyReport NotifySettlement
    NotifyWebPaymentStarted PublishFirmwareStatusNotification ReportChargingProfiles
    ReportDERControl ReservationStatusUpdate SecurityEventNotification
    SignedFirmwareStatusNotification StatusNotification StopTransaction TransactionEvent
  )

  @doc "The text of the answer to a CALL."
  @spec text(id :: String.t(), action :: String.t(), payload :: map(), context()) :: binary()
  def text(id, action, payload, context) do
    case answer(context.family, action, payload, context) do
      {:error, code} -> Envelope.error(id, code, "the CSMS is not available")
      answer -> Envelope.result(id, answer)
    end
  end

  defp answer(_family, "BootNotification", _payload, context) do
    %{"status" => "Accepted", "currentTime" => now(context), "interval" => context.interval}
  end

  defp answer(_family, "Heartbeat", _payload, context), do: %{"currentTime" => now(context)}

  defp answer(:v16, "Authorize", _payload, context), do: %{"idTagInfo" => tag_info(context)}

  defp answer(:v16, "StartTransaction", _payload, context) do
    %{"transactionId" => context.transaction_id, "idTagInfo" => tag_info(context)}
  end

  defp answer(:v2, "Authorize", _payload, context), do: %{"idTokenInfo" => token_info(context)}

  # OCPP 2.0.1 E01.FR.12: the answer holds the state of the card when the
  # request holds a card.
  defp answer(:v2, "TransactionEvent", %{"idToken" => _token}, context) do
    %{"idTokenInfo" => token_info(context)}
  end

  defp answer(_family, "DataTransfer", _payload, _context), do: %{"status" => "Rejected"}
  defp answer(_family, "SignCertificate", _payload, _context), do: %{"status" => "Rejected"}
  defp answer(:v2, "GetCertificateStatus", _payload, _context), do: %{"status" => "Failed"}

  defp answer(:v2, "Get15118EVCertificate", _payload, _context) do
    %{"status" => "Failed", "exiResponse" => ""}
  end

  defp answer(:v2, "NotifyEVChargingNeeds", _payload, _context), do: %{"status" => "Rejected"}
  defp answer(:v2, "NotifyEVChargingSchedule", _payload, _context), do: %{"status" => "Accepted"}
  defp answer(:v2, "PullDynamicScheduleUpdate", _payload, _context), do: %{"status" => "Rejected"}
  defp answer(:v2, "OpenPeriodicEventStream", _payload, _context), do: %{"status" => "Rejected"}

  defp answer(_family, action, _payload, _context)
       when action in ["VatNumberValidation", "GetCertificateChainStatus"],
       do: {:error, "InternalError"}

  defp answer(_family, action, _payload, _context) when action in @confirmed, do: %{}
  defp answer(_family, _action, _payload, _context), do: {:error, "NotImplemented"}

  defp tag_info(context) do
    %{"status" => if(context.accept_card?, do: "Accepted", else: "Invalid")}
  end

  defp token_info(context) do
    %{"status" => if(context.accept_card?, do: "Accepted", else: "Unknown")}
  end

  defp now(context), do: context.time |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
end
