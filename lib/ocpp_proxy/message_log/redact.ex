defmodule OcppProxy.MessageLog.Redact do
  @moduledoc """
  Hides passwords in a message before the log stores it. The message that
  travels to the other side does not change.
  """

  alias OCPPJ.Envelope

  @hidden "***"

  # OCPP 1.6 Security Whitepaper (AuthorizationKey) and OCPP 2.0.1 Part 2
  # (BasicAuthPassword of SecurityCtrlr).
  @secret_names ["authorizationkey", "basicauthpassword"]

  # Fields of SetNetworkProfile (OCPP 2.0.1 and 2.1) that hold a password.
  @secret_fields ["basicAuthPassword", "apnPassword"]

  @url_password ~r{(://[^/@:\s]*:)[^/@\s]*@}

  @doc "The text of the message with `***` in the place of each password."
  @spec frame(binary(), {:ok, Envelope.t()} | {:error, atom()}) :: binary()
  def frame(text, {:ok, envelope}) do
    case hide(envelope.payload) do
      payload when payload == envelope.payload -> text
      payload -> JSON.encode!(message(envelope, payload))
    end
  end

  # Nobody can tell where the password is in a broken message.
  def frame(text, {:error, _reason}) do
    lower = String.downcase(text)

    if String.contains?(lower, @secret_names) or String.match?(text, @url_password),
      do: @hidden,
      else: text
  end

  defp message(%Envelope{type: :call} = message, payload),
    do: [2, message.id, message.action, payload]

  defp message(%Envelope{type: :send} = message, payload),
    do: [6, message.id, message.action, payload]

  defp message(%Envelope{type: :call_result} = message, payload), do: [3, message.id, payload]

  defp message(%Envelope{type: :call_error} = message, payload),
    do: [4, message.id, message.error_code, message.error_description, payload]

  defp message(%Envelope{type: :call_result_error} = message, payload),
    do: [5, message.id, message.error_code, message.error_description, payload]

  defp hide(%{} = map) do
    map = Map.new(map, fn {field, value} -> {field, hide_field(field, value)} end)

    cond do
      secret_name?(map["key"]) and is_map_key(map, "value") ->
        %{map | "value" => @hidden}

      secret_variable?(map["variable"]) and is_map_key(map, "attributeValue") ->
        %{map | "attributeValue" => @hidden}

      true ->
        map
    end
  end

  defp hide(list) when is_list(list), do: Enum.map(list, &hide/1)
  defp hide(text) when is_binary(text), do: String.replace(text, @url_password, "\\1#{@hidden}@")
  defp hide(other), do: other

  defp hide_field(field, value) when field in @secret_fields and is_binary(value), do: @hidden

  defp hide_field("vpn", %{} = vpn) do
    Map.new(vpn, fn
      {field, value} when field in ["password", "key"] and is_binary(value) -> {field, @hidden}
      other -> other
    end)
  end

  defp hide_field(_field, value), do: hide(value)

  defp secret_variable?(%{"name" => name}), do: secret_name?(name)
  defp secret_variable?(_other), do: false

  defp secret_name?(name) when is_binary(name), do: String.downcase(name) in @secret_names
  defp secret_name?(_other), do: false
end
