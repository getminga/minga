defmodule MingaEditor.State.Conversations do
  @moduledoc "Editor-owned conversations, keyed only by their durable session IDs."

  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @type t :: %{Conversation.id() => Conversation.t()}

  @doc "Registers a conversation; an existing entry keeps its presentation and draft."
  @spec open(EditorState.t(), Conversation.t()) :: EditorState.t()
  def open(%EditorState{conversations: conversations} = state, %Conversation{id: id} = entry) do
    entry = Conversation.set_opened_order(entry, map_size(conversations))
    %{state | conversations: Map.put_new(conversations, id, entry)}
  end

  @spec fetch(EditorState.t(), Conversation.id()) :: {:ok, Conversation.t()} | :error
  def fetch(%EditorState{conversations: conversations}, id), do: Map.fetch(conversations, id)

  @doc "A disconnected pane presents a transcript but never its retained composer."
  @spec disconnected?(EditorState.t(), Conversation.id() | nil) :: boolean()
  def disconnected?(state, id),
    do: match?({:ok, %{remote_session: %{connection_status: :disconnected}}}, fetch(state, id))

  @doc "Includes background tabs, but never a stale snapshot of the live workspace."
  @spec mounted?(EditorState.t(), Conversation.id()) :: boolean()
  def mounted?(state, id) do
    Windows.find_conversation(state.workspace.windows, id) != nil or
      in_background_tab?(MingaEditor.Shell.Runtime.traditional_tab_bar(state.shell_runtime), id)
  end

  defp in_background_tab?(nil, _id), do: false

  defp in_background_tab?(%{tabs: tabs, active_id: active}, id) do
    Enum.any?(tabs, fn
      %{id: tab, context: %{windows: %Windows{} = windows}} when tab != active ->
        Windows.find_conversation(windows, id) != nil

      _ ->
        false
    end)
  end

  @doc "The conversation `step` places from `id` in the order they were opened, wrapping at either end."
  @spec neighbor(EditorState.t(), Conversation.id(), 1 | -1) :: Conversation.id()
  def neighbor(%EditorState{conversations: conversations}, id, step) do
    ids = conversations |> Map.values() |> Enum.sort_by(& &1.opened_order) |> Enum.map(& &1.id)

    case Enum.find_index(ids, &(&1 == id)) do
      nil -> id
      index -> Enum.at(ids, Integer.mod(index + step, length(ids)))
    end
  end

  @doc "Resolves an attached pid to its presentation identity at the event boundary."
  @spec id_for_session(EditorState.t(), pid() | nil) :: Conversation.id() | nil
  def id_for_session(%EditorState{}, nil), do: nil

  def id_for_session(%EditorState{conversations: conversations}, session) when is_pid(session) do
    Enum.find_value(conversations, fn
      {id, %Conversation{session: ^session}} -> id
      _entry -> nil
    end)
  end

  @spec update(EditorState.t(), Conversation.id(), (Conversation.t() -> Conversation.t())) ::
          EditorState.t()
  def update(%EditorState{conversations: conversations} = state, id, transition) do
    case Map.fetch(conversations, id) do
      {:ok, entry} ->
        updated = update_help_grant(entry, transition.(entry))
        %{state | conversations: Map.put(conversations, id, updated)}

      :error ->
        state
    end
  end

  @spec update_help_grant(Conversation.t(), Conversation.t()) :: Conversation.t()
  defp update_help_grant(previous, updated) do
    cond do
      previous.project_root != updated.project_root or
        previous.remote_session != updated.remote_session or
          previous.read_only_peek != updated.read_only_peek ->
        revoke_review_trials(previous.session)

        origin =
          case {previous.command_help_grant, previous.command_help_origin} do
            {nil, {%{project: same}, _} = origin}
            when same == updated.project_root and is_nil(updated.remote_session) and
                   is_nil(updated.read_only_peek) ->
              origin

            _ ->
              nil
          end

        Conversation.attach_command_help(updated, origin, nil)

      previous.session != updated.session ->
        revoke_review_trials(previous.session)
        Conversation.attach_command_help(updated, previous.command_help_origin, nil)

      true ->
        updated
    end
  end

  defp revoke_review_trials(session) when is_pid(session),
    do: Minga.LiveDefinition.Admission.conversation_changed(session)

  defp revoke_review_trials(_session), do: :ok

  @spec ended(EditorState.t(), Conversation.id(), :idle | :error) :: EditorState.t()
  def ended(%EditorState{} = state, id, status),
    do: update(state, id, &Conversation.session_ended(&1, status))

  @spec close(EditorState.t(), Conversation.id()) :: EditorState.t()
  def close(%EditorState{conversations: conversations, last_conversation: last} = state, id) do
    case Map.pop(conversations, id) do
      {%Conversation{ui: ui}, retained} ->
        _dismissed = MingaEditor.Agent.PromptBuffer.return_to_draft(ui)
        %{state | conversations: retained, last_conversation: without(last, id)}

      {nil, _retained} ->
        %{state | last_conversation: without(last, id)}
    end
  end

  @spec without(Conversation.id() | nil, Conversation.id()) :: Conversation.id() | nil
  defp without(id, id), do: nil
  defp without(last, _id), do: last

  @spec remember(EditorState.t(), Conversation.id()) :: EditorState.t()
  def remember(%EditorState{} = state, id) when is_binary(id),
    do: %{state | last_conversation: id}

  @spec focused_id(EditorState.t()) :: Conversation.id() | nil
  def focused_id(%EditorState{workspace: %{windows: windows}}) do
    case Windows.active_struct(windows) do
      %Window{content: {:agent_chat, id}} when is_binary(id) -> id
      %Window{content: {:subagent_peek, {parent, _identity}}} -> window_id(windows, parent)
      _ordinary -> nil
    end
  end

  @spec window_id(Windows.t(), Window.id()) :: Conversation.id() | nil
  def window_id(%Windows{} = windows, window) do
    case Windows.fetch(windows, window) do
      {:ok, %Window{content: {:agent_chat, id}}} when is_binary(id) -> id
      _other -> nil
    end
  end

  @spec session(EditorState.t() | %{shell_runtime: MingaEditor.Shell.Runtime.t()}) ::
          pid() | nil
  def session(%EditorState{last_conversation: id} = state) when is_binary(id) do
    case fetch(state, id) do
      {:ok, %Conversation{session: session}} -> session
      :error -> nil
    end
  end

  def session(%{shell_runtime: runtime}), do: MingaEditor.Shell.Runtime.active_session(runtime)

  @spec put_ui(EditorState.t(), Conversation.id(), UIState.t()) :: EditorState.t()
  def put_ui(%EditorState{} = state, id, %UIState{} = ui),
    do: update(state, id, &Conversation.set_ui(&1, ui))

  @spec retire_prompt_buffer(EditorState.t(), pid()) :: EditorState.t()
  def retire_prompt_buffer(%EditorState{conversations: conversations} = state, buffer) do
    Enum.reduce(conversations, state, fn
      {id, %Conversation{ui: %{panel: panel}}}, acc
      when panel.prompt_buffer == buffer or panel.history_preview == buffer ->
        update(acc, id, &Conversation.retire_prompt_buffer(&1, buffer))

      _entry, acc ->
        acc
    end)
  end

  @doc "Returns the retained error reason for a restored Home draft still bound to `session`, or nil."
  @spec restored_home_draft_error(EditorState.t(), pid() | nil) :: String.t() | nil
  def restored_home_draft_error(%EditorState{} = state, session) when is_pid(session) do
    case id_for_session(state, session) do
      nil -> nil
      id -> restored_home_draft_error(state, id, session)
    end
  end

  def restored_home_draft_error(%EditorState{}, _session), do: nil

  @doc "Returns the retained error reason for a restored Home draft in conversation `id` still bound to `session`."
  @spec restored_home_draft_error(EditorState.t(), Conversation.id(), pid() | nil) ::
          String.t() | nil
  def restored_home_draft_error(%EditorState{} = state, id, session)
      when is_binary(id) and is_pid(session) do
    case fetch(state, id) do
      {:ok, %Conversation{session: ^session, restored_home_draft_error: reason}}
      when is_binary(reason) and reason != "" ->
        reason

      _other ->
        nil
    end
  end

  def restored_home_draft_error(%EditorState{}, _id, _session), do: nil

  @spec open_in_split(EditorState.t(), Conversation.id()) :: EditorState.t()
  def open_in_split(%EditorState{} = state, id) when is_binary(id),
    do: ConversationWorkflow.open(state, id)
end
