defmodule MingaEditor.State.Conversation.RemoteSession do
  @moduledoc "Durable remote attachment identity and replay cursor for a conversation."

  @typedoc "Remote connection status."
  @type connection_status :: :connected | :disconnected | :ended | :unavailable

  @typedoc "Durable remote attachment metadata."
  @type t :: %__MODULE__{
          server_name: String.t(),
          endpoint: String.t() | nil,
          offer: pos_integer(),
          retry_revision: :awaiting_nodedown | reference() | nil,
          activation:
            :idle
            | :checking
            | :connecting
            | {:attaching, Minga.Distribution.ConnectionManager.destination()}
            | {:failed, String.t()},
          session_id: String.t(),
          connection_status: connection_status(),
          last_seen_event_id: non_neg_integer()
        }

  @enforce_keys [:server_name, :session_id, :connection_status]
  defstruct [
    :server_name,
    :session_id,
    :connection_status,
    :endpoint,
    :offer,
    :retry_revision,
    activation: :idle,
    last_seen_event_id: 0
  ]

  @doc "Creates durable remote metadata."
  @spec new(String.t(), String.t(), connection_status(), non_neg_integer()) :: t()
  def new(server_name, session_id, status \\ :connected, last_seen_event_id \\ 0)
      when is_binary(server_name) and is_binary(session_id) and
             status in [:connected, :disconnected, :ended, :unavailable] and
             is_integer(last_seen_event_id) and last_seen_event_id >= 0 do
    %__MODULE__{
      server_name: server_name,
      session_id: session_id,
      connection_status: status,
      offer: System.unique_integer([:positive, :monotonic]),
      last_seen_event_id: last_seen_event_id
    }
  end

  @spec at(t(), String.t() | nil) :: t()
  def at(%__MODULE__{} = remote, endpoint), do: %{remote | endpoint: endpoint}

  @spec activation(
          t(),
          :idle
          | :checking
          | :connecting
          | {:attaching, Minga.Distribution.ConnectionManager.destination()}
          | {:failed, String.t()}
        ) :: t()
  # Every pending phase presents the same Cancel action. A click can race the
  # registry reply or handshake, but never the start of another request.
  def activation(%__MODULE__{activation: :checking} = remote, :connecting),
    do: %{remote | activation: :connecting}

  def activation(%__MODULE__{activation: :connecting} = remote, {:attaching, _} = phase),
    do: %{remote | activation: phase}

  def activation(%__MODULE__{} = remote, phase),
    do: %{
      remote
      | activation: phase,
        retry_revision: nil,
        offer: System.unique_integer([:positive, :monotonic])
    }

  @doc "Updates the last seen event id."
  @spec set_last_seen_event_id(t(), non_neg_integer()) :: t()
  def set_last_seen_event_id(%__MODULE__{} = remote_session, event_id)
      when is_integer(event_id) and event_id >= 0 do
    %{remote_session | last_seen_event_id: event_id}
  end

  @doc "Updates the connection status."
  @spec set_connection_status(t(), connection_status()) :: t()
  def set_connection_status(%__MODULE__{} = remote_session, status)
      when status in [:connected, :disconnected, :ended, :unavailable] do
    activation(%{remote_session | connection_status: status}, :idle)
  end

  @doc "Returns true when the remote metadata points at the server/session pair."
  @spec matches?(t(), String.t(), String.t()) :: boolean()
  def matches?(
        %__MODULE__{server_name: server_name, session_id: session_id},
        server_name,
        session_id
      ),
      do: true

  def matches?(%__MODULE__{}, _server_name, _session_id), do: false

  @doc "Returns true when the remote metadata belongs to the server."
  @spec server?(t(), String.t()) :: boolean()
  def server?(%__MODULE__{server_name: server_name}, server_name), do: true
  def server?(%__MODULE__{}, _server_name), do: false
end
