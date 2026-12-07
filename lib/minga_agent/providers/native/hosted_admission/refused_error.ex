defmodule MingaAgent.Providers.Native.HostedAdmission.RefusedError do
  @moduledoc """
  Raised inside ReqLLM's `on_finch_request` hook when admission refuses the prepared request.

  ReqLLM's hook contract returns a request and has no tagged refusal, so raising is how the gate stops the build before a connection opens. The exception carries only the secret-free refusal reason, never request headers or body, because ReqLLM logs the exception it rescues.
  """

  @enforce_keys [:reason]
  defexception [:reason]

  @type t :: %__MODULE__{reason: term()}

  @impl Exception
  @spec message(t()) :: String.t()
  def message(%__MODULE__{reason: reason}), do: "request admission refused: #{inspect(reason)}"
end
