defmodule MingaEditor.Agent.SubagentPeekComposer do
  @moduledoc """
  Keeps each child's draft and correlates sends without touching the parent composer.

  A message goes to the child through its parent's session, the way the parent's `task_message` tool sends one: within the child's current request while it works, or as a follow-up once it ended.
  """

  alias Minga.Buffer.Document
  alias MingaAgent.Session
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Subagent
  alias MingaEditor.State
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @type target :: {Window.id(), Subagent.identity()}
  @type edit ::
          {:insert, String.t()}
          | :backspace
          | :delete
          | {:move_to, Document.position()}
          | {:move, :left | :right | :up | :down}
  @typep draft :: %{
           text: Document.t(),
           action: {pid(), Session.child_action_target()} | nil,
           submission: {reference(), String.t()} | nil,
           notice: String.t() | nil
         }
  @type t :: %__MODULE__{
          focused: target() | nil,
          drafts: %{Subagent.identity() => draft()}
        }

  defstruct focused: nil, drafts: %{}

  @doc "Returns the currently focused child identity only while the matching pane stays active."
  @spec focused(State.t()) :: target() | nil
  def focused(
        %State{agent_connection: %{peek_composer: %{focused: {window_id, identity} = target}}} =
          state
      ) do
    windows = state.workspace.windows

    case Windows.active_struct(windows) do
      %Window{id: ^window_id, content: {:subagent_peek, {parent, ^identity}}} ->
        if parent_conversation?(windows, parent, identity), do: target

      _other ->
        nil
    end
  end

  def focused(%State{}), do: nil

  @doc "Focuses the composer for the exact displayed child."
  @spec focus(State.t(), target()) :: State.t()
  def focus(state, {window_id, identity} = target) do
    case Windows.active_struct(state.workspace.windows) do
      %Window{id: ^window_id, content: {:subagent_peek, {parent, ^identity}}} ->
        if parent_conversation?(state.workspace.windows, parent, identity) do
          composer = state.agent_connection.peek_composer
          State.install_subagent_peek_composer(state, %{composer | focused: target})
        else
          state
        end

      _other ->
        state
    end
  end

  @spec parent_conversation?(Windows.t(), Window.id(), Subagent.identity()) ::
          boolean()
  defp parent_conversation?(windows, parent, {conversation_id, _child}) do
    case Windows.fetch(windows, parent) do
      {:ok, %Window{content: {:agent_chat, ^conversation_id}}} -> true
      _not_parent -> false
    end
  end

  @doc "Returns to inspection without altering any draft."
  @spec blur(State.t()) :: State.t()
  def blur(state) do
    case state.agent_connection.peek_composer do
      %__MODULE__{focused: nil} -> state
      composer -> State.install_subagent_peek_composer(state, %{composer | focused: nil})
    end
  end

  @doc "Returns the draft, cursor and admission notice for this child."
  @spec presentation(t(), Subagent.identity()) ::
          {String.t(), Document.position(), boolean(), String.t() | nil}
  def presentation(%__MODULE__{} = composer, identity) do
    case Map.fetch(composer.drafts, identity) do
      {:ok, draft} ->
        {Document.content(draft.text), Document.cursor(draft.text), draft.submission != nil,
         draft.notice}

      :error ->
        {"", {0, 0}, false, nil}
    end
  end

  @doc "Edits only the child composer that owns focus."
  @spec edit(State.t(), target(), edit()) :: State.t()
  def edit(state, {_, identity} = target, operation) do
    if focused(state) == target do
      draft = draft(state, identity)
      replace_draft(state, identity, %{draft | text: edit_document(draft.text, operation)})
    else
      state
    end
  end

  @doc "Sends this exact draft to its owning child through the parent's session."
  @spec submit(State.t(), target()) :: State.t()
  def submit(state, {_, identity} = target) do
    if focused(state) == target do
      case draft(state, identity) do
        %{submission: nil} = draft -> send_draft(state, identity, draft)
        %{submission: {_token, _submitted_text}} -> state
      end
    else
      state
    end
  end

  @doc "A send receipts the exact snapshot, not whatever text is currently in the active pane."
  @spec sent(State.t(), Subagent.identity(), reference(), term()) :: State.t()
  def sent(state, identity, token, result) do
    case Map.get(state.agent_connection.peek_composer.drafts, identity) do
      %{submission: {^token, submitted}} = draft ->
        replace_draft(state, identity, finish(draft, submitted, result))

      _stale ->
        state
    end
  end

  @spec draft(State.t(), Subagent.identity()) :: draft()
  defp draft(state, identity) do
    case Map.fetch(state.agent_connection.peek_composer.drafts, identity) do
      {:ok, %{text: text, submission: nil} = draft} ->
        if Document.content(text) == "",
          do: %{draft | action: Tasks.child_action(state.agent_connection.tasks, identity)},
          else: draft

      {:ok, draft} ->
        draft

      :error ->
        action = Tasks.child_action(state.agent_connection.tasks, identity)
        %{text: Document.new(), action: action, submission: nil, notice: nil}
    end
  end

  @spec replace_draft(State.t(), Subagent.identity(), draft()) :: State.t()
  defp replace_draft(state, identity, draft) do
    composer = state.agent_connection.peek_composer

    State.install_subagent_peek_composer(state, %{
      composer
      | drafts: Map.put(composer.drafts, identity, draft)
    })
  end

  @spec edit_document(Document.t(), edit()) :: Document.t()
  defp edit_document(document, {:insert, text}), do: Document.insert_text(document, text)
  defp edit_document(document, :backspace), do: Document.delete_before(document)
  defp edit_document(document, :delete), do: Document.delete_at(document)
  defp edit_document(document, {:move_to, position}), do: Document.move_to(document, position)
  defp edit_document(document, {:move, direction}), do: Document.move(document, direction)

  @spec send_draft(State.t(), Subagent.identity(), draft()) :: State.t()
  defp send_draft(state, identity, draft) do
    text = Document.content(draft.text)

    if String.trim(text) == "" do
      state
    else
      token = make_ref()
      editor = self()
      action = draft.action

      work = fn ->
        send(editor, {:subagent_peek_sent, identity, token, deliver(action, text)})
      end

      case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
        {:ok, _pid} ->
          replace_draft(state, identity, %{draft | submission: {token, text}, notice: nil})

        {:error, reason} ->
          replace_draft(state, identity, %{draft | notice: refusal(reason)})
      end
    end
  end

  @spec deliver({pid(), Session.child_action_target()} | nil, String.t()) :: term()
  defp deliver(nil, _content), do: {:error, :subagent_unavailable}

  defp deliver({parent, target}, content) do
    Session.message_child(parent, target, content)
  catch
    :exit, _reason -> {:error, :subagent_unavailable}
  end

  @spec finish(draft(), String.t(), term()) :: draft()
  defp finish(%{text: text} = draft, submitted, :ok) do
    if Document.content(text) == submitted do
      %{draft | text: Document.new(), submission: nil, notice: nil}
    else
      %{
        draft
        | submission: nil,
          notice: "Message sent. Edits made while sending stayed in the draft."
      }
    end
  end

  defp finish(draft, _submitted, {:error, reason}),
    do: %{draft | submission: nil, notice: refusal(reason)}

  @spec refusal(term()) :: String.t()
  defp refusal(:stale_child),
    do: "That subagent belonged to a previous conversation. Draft kept."

  defp refusal(:child_starting),
    do: "The subagent is still starting. Draft kept."

  defp refusal(:child_busy),
    do: "The subagent is busy. Draft kept."

  defp refusal(reason)
       when reason in [:subagent_unavailable, :child_not_found, :child_session_gone],
       do: "This subagent is no longer available. Draft kept."

  defp refusal(reason), do: "Could not message this subagent: #{inspect(reason)}. Draft kept."
end
