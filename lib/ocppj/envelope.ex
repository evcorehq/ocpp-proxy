defmodule OCPPJ.Envelope do
  @moduledoc """
  The envelope of an OCPP-J message: the message type, the message id, the
  action and the payload.

  It covers the message types of OCPP-J 1.6 and 2.0.1 (CALL, CALLRESULT and
  CALLERROR, section 4.2 of OCPP-J 1.6) and the two that OCPP-J 2.1 adds
  (CALLRESULTERROR and SEND). It reads the envelope only: it does not check
  the action or the fields of the payload.
  """

  @type type :: :call | :call_result | :call_error | :call_result_error | :send

  @type reason :: :not_json | :not_an_array | :unknown_type | :not_an_envelope

  @type t :: %__MODULE__{
          type: type(),
          id: String.t(),
          action: String.t() | nil,
          payload: map(),
          error_code: String.t() | nil,
          error_description: String.t() | nil
        }

  @enforce_keys [:type, :id, :payload]
  defstruct [:type, :id, :action, :payload, :error_code, :error_description]

  @doc """
  Reads the envelope of a message. For the two error types, `payload` holds
  the error details.
  """
  @spec parse(binary()) :: {:ok, t()} | {:error, reason()}
  def parse(text) do
    case JSON.decode(text) do
      {:ok, message} when is_list(message) -> envelope(message)
      {:ok, _other} -> {:error, :not_an_array}
      {:error, _reason} -> {:error, :not_json}
    end
  end

  defp envelope([2, id, action, payload]), do: request(:call, id, action, payload)
  defp envelope([6, id, action, payload]), do: request(:send, id, action, payload)

  defp envelope([3, id, payload]) when is_binary(id) and is_map(payload) do
    {:ok, %__MODULE__{type: :call_result, id: id, payload: payload}}
  end

  defp envelope([4 | rest]), do: error(:call_error, rest)
  defp envelope([5 | rest]), do: error(:call_result_error, rest)
  defp envelope([]), do: {:error, :not_an_envelope}
  defp envelope([type | _rest]) when type in [2, 3, 6], do: {:error, :not_an_envelope}
  defp envelope(_message), do: {:error, :unknown_type}

  defp request(type, id, action, payload)
       when is_binary(id) and is_binary(action) and is_map(payload) do
    {:ok, %__MODULE__{type: type, id: id, action: action, payload: payload}}
  end

  defp request(_type, _id, _action, _payload), do: {:error, :not_an_envelope}

  defp error(type, [id, code, description, details])
       when is_binary(id) and is_binary(code) and is_binary(description) and is_map(details) do
    {:ok,
     %__MODULE__{
       type: type,
       id: id,
       error_code: code,
       error_description: description,
       payload: details
     }}
  end

  defp error(_type, _rest), do: {:error, :not_an_envelope}
end
