defmodule MingaAgent.Provider.Help do
  @moduledoc "Session-scoped installed Help for registered agent providers."

  @opaque binding :: reference()

  @doc """
  Lists the installed Help lookup available to this provider generation. Use the `:subscriber` and `:help_binding` from provider startup, and call after startup completes.
  """
  @spec list_for_session(pid(), binding()) :: {:ok, [map()]} | {:error, term()}
  def list_for_session(_subscriber, _binding), do: {:error, :host_required}

  @doc """
  Runs the lookup for an active Minga request. Use the request ID from `send_prompt/2` or `continue/2`. Transport correlation IDs stay with the provider.

  Call from a transport worker, so user approval can wait without blocking the provider process. A success returns a status and bounded text. Do not persist the binding or send it over the provider transport.
  """
  @spec call_for_session(pid(), binding(), String.t(), String.t(), term()) ::
          {:ok, map()} | {:error, term()}
  def call_for_session(_subscriber, _binding, _request_id, _name, _arguments),
    do: {:error, :host_required}
end
