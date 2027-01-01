defmodule MingaEditor.Agent.RetainedOutputTarget do
  @moduledoc "Identifies one tool card in a committed resident transcript presentation."

  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.UI.Picker.AgentRetainedOutputSource
  alias MingaEditor.Window
  alias MingaEditor.WindowFocus

  @type scope :: {String.t(), reference(), reference()}
  @type offer :: <<_::128>>

  @enforce_keys [:offer, :message_id]
  defstruct [:offer, :message_id]
  @type t :: %__MODULE__{offer: offer(), message_id: pos_integer()}

  @doc "Builds the target of the frontend action from its decoded wire fields."
  @spec new(offer(), pos_integer()) :: t()
  def new(offer, message_id), do: %__MODULE__{offer: offer, message_id: message_id}

  @doc "Projects a stable action offer only for a completed tool occurrence with retained bytes."
  @spec offer(scope() | nil, pos_integer(), ToolCall.t()) :: offer() | nil
  def offer({conversation, epoch, generation}, id, %ToolCall{
        status: status,
        output: %Output{reference: %Reference{token: token, sha256: digest}}
      })
      when status != :running do
    scope = :erlang.term_to_binary({conversation, epoch, generation, id})
    :sha256 |> :crypto.hash([scope, token, digest]) |> binary_part(0, 16)
  end

  def offer(_scope, _id, _tool), do: nil

  @doc "Resolves the owning conversation, connection target, transcript projection, and focused item."
  @spec origin_projection(State.t()) ::
          {:ok, String.t(), ConnectionTarget.t(), TranscriptProjection.t(),
           MingaEditor.Agent.TranscriptNav.target() | nil}
          | {:error, :connection_unavailable}
  def origin_projection(state) do
    with {:ok, conversation, %{target: %ConnectionTarget{} = target}, _parent} <- origin(state),
         {:ok,
          %{
            panel: %{
              transcript: %TranscriptProjection{} = projection,
              focused_transcript_item: focused
            }
          }} <-
           ConnectionAction.owner(state, target) do
      {:ok, conversation, target, projection, focused}
    else
      _unavailable -> {:error, :connection_unavailable}
    end
  end

  @doc "Opens only an unchanged, explicitly offered result in the originating conversation."
  @spec open(State.t(), t()) :: State.t()
  def open(state, %__MODULE__{offer: offer, message_id: id}) do
    with {:ok, conversation, %{target: %ConnectionTarget{} = target}, parent} <- origin(state),
         {:ok, %{panel: %{transcript: projection}}} <- ConnectionAction.owner(state, target),
         {^id,
          {:tool_call, %ToolCall{output: %Output{reference: %Reference{} = reference}} = tool}} <-
           TranscriptProjection.visible_pair(projection, id),
         ^offer <- offer({conversation, target.epoch, projection.generation}, id, tool),
         {:ok, focused} <- focus_parent(state, parent) do
      AgentRetainedOutputSource.open(focused, conversation, target, id, reference)
    else
      _stale ->
        NoticeWorkflow.publish(
          state,
          "The displayed tool result changed or is no longer retained."
        )
    end
  end

  @spec origin(State.t()) ::
          {:ok, String.t(), ConnectionSnapshot.t(), Window.id() | nil}
          | {:error, :connection_unavailable}
  defp origin(%State{workspace: %{windows: windows}} = state) do
    case Windows.active_struct(windows) do
      %Window{content: {:subagent_peek, {parent, {conversation, _invocation}}}} ->
        with {:ok, %Window{content: {:agent_chat, ^conversation}}} <-
               Windows.fetch(windows, parent),
             {:ok,
              %Conversation{
                session: session,
                ui: %{
                  connection:
                    %ConnectionSnapshot{target: %{session: session, session_id: ^conversation}} =
                      snapshot
                }
              }} <- Conversations.fetch(state, conversation) do
          {:ok, conversation, snapshot, parent}
        else
          _stale -> {:error, :connection_unavailable}
        end

      _other ->
        case ConnectionAction.origin(state) do
          {:ok, conversation, snapshot} -> {:ok, conversation, snapshot, nil}
          {:error, _reason} = error -> error
        end
    end
  end

  @spec focus_parent(State.t(), Window.id() | nil) :: WindowFocus.focus_result()
  defp focus_parent(state, nil), do: {:ok, state}
  defp focus_parent(state, parent), do: WindowFocus.focus_result(state, parent)
end
