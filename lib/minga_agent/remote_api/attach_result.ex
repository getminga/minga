defmodule MingaAgent.RemoteAPI.AttachResult do
  @moduledoc "Attach result returned by the remote API broker."

  alias MingaAgent.RemoteAPI.SessionInfo
  alias MingaAgent.Session
  alias MingaAgent.SessionMetadata

  @type role :: :driver | :viewer

  @enforce_keys [
    :session_id,
    :pid,
    :token,
    :role,
    :transcript,
    :snapshot,
    :metadata,
    :events,
    :latest_event_id
  ]
  defstruct [
    :session_id,
    :pid,
    :token,
    :role,
    :transcript,
    :snapshot,
    :metadata,
    events: [],
    latest_event_id: 0
  ]

  @type t :: %__MODULE__{
          session_id: String.t(),
          pid: pid(),
          token: String.t(),
          role: role(),
          transcript: Session.editor_transcript_snapshot(),
          snapshot: Session.editor_snapshot(),
          metadata: SessionMetadata.t(),
          events: [MingaAgent.EventLog.EventRecord.t()],
          latest_event_id: non_neg_integer()
        }

  @doc "Creates an attach result from session info and snapshot data."
  @spec new(
          SessionInfo.t(),
          role(),
          Session.editor_transcript_snapshot(),
          Session.editor_snapshot(),
          keyword()
        ) :: t()
  def new(
        %SessionInfo{details: {:available, metadata}} = info,
        role,
        transcript,
        snapshot,
        opts \\ []
      )
      when role in [:driver, :viewer] do
    %__MODULE__{
      session_id: info.session_id,
      pid: info.pid,
      token: info.token,
      role: role,
      transcript: transcript,
      snapshot: snapshot,
      metadata: metadata,
      events: Keyword.get(opts, :events, []),
      latest_event_id: Keyword.get(opts, :latest_event_id, 0)
    }
  end
end
