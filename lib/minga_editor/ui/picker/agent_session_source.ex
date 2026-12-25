defmodule MingaEditor.UI.Picker.AgentSessionSource do
  @moduledoc """
  Picker source for agent sessions.

  Select a live or saved conversation by its session ID. Archived saved conversations have a separate view. Live conversations remain visible in recents.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Distribution.ConnectionManager
  alias Minga.Core.Plural
  alias Minga.Design.Tokens
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.SwitcherSections

  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaEditor.Agent.ModelChoices
  alias MingaEditor.Agent.SessionOrganization
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.Commands.Agent
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.SessionFollowUp

  @typedoc "How a saved record reopens: a conversation, an unsent draft, or a legacy import."
  @type saved_kind :: :disk | :draft_only | :legacy_import
  @typep saved_origin :: {String.t(), pid()}

  @doc "Opens Sessions with the exact displayed conversation for organization actions."
  @spec open(State.t(), map()) :: State.t()
  def open(state, context \\ %{}) do
    context = Map.put(context, :organization_origin, SessionOrganization.origin(state))
    PickerUI.open(state, __MODULE__, context)
  end

  @impl true
  @spec title() :: String.t()
  def title, do: "Sessions"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{} = ctx) do
    {archived, recent} =
      ctx
      |> session_store_dir()
      |> SessionStore.list_recoverable()
      |> Enum.split_with(&archived_recovery?/1)

    origin = saved_origin(ctx)
    now = System.os_time(:second)

    if archive_view?(ctx) do
      [
        archive_navigation(ctx, :recent)
        | merge_candidates(local_candidates(ctx, :archived, now), archived, origin, now)
      ]
    else
      local_candidates(ctx, :recent, now)
      |> merge_candidates(recent, origin, now)
      |> maybe_add_archive_navigation(archived, ctx)
    end
  end

  @impl true
  @spec empty(Empty.request()) :: Empty.t()
  def empty(%{total: 0}) do
    %Empty{
      title: "No sessions yet.",
      why: "Start a new session to begin a conversation.",
      rows: [Empty.command_row(:agent_new_session, "New session")],
      typing?: false
    }
  end

  def empty(%{query: query}) do
    %Empty{
      title: "No session matches #{Empty.quoted(query)}.",
      why: "Try another name or start a new session.",
      rows: [Empty.command_row(:agent_new_session, "New session")]
    }
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:next_step, {:command, _command}}} = item, state),
    do: Empty.run_command(item, state)

  def on_select(%Item{id: {:archive_navigation, context}}, state) do
    open(state, context)
  end

  def on_select(%Item{id: {:archive_session, displayed, next}}, state) do
    if SessionOrganization.origin(state) == displayed do
      SessionOrganization.start(state, displayed, {:archive, next})
    else
      NoticeWorkflow.publish(state, "Session changed. Reopen Sessions.")
    end
  end

  def on_select(%Item{id: {id, {:live, session}}}, state) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session}} ->
        state
        |> Agent.open_session(id)
        |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.release()
        |> MingaEditor.Shell.Traditional.TasksDrawerWorkflow.release()
        |> DraftWorkflow.recover_recall_conflict(session, id)

      _changed ->
        NoticeWorkflow.publish(state, "Session changed. Reopen Sessions.")
    end
  end

  def on_select(%Item{id: {_id, {:remote, server_name, session_id, remote_pid, token}}}, state) do
    Agent.connect_remote_session(state, server_name, session_id, remote_pid, token)
  end

  def on_select(%Item{id: {session_id, {kind, _origin}}}, state)
      when kind in [:disk, :draft_only] do
    state
    |> Agent.open_session(session_id)
    |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.release()
    |> MingaEditor.Shell.Traditional.TasksDrawerWorkflow.release()
  end

  def on_select(%Item{id: {source, {:legacy_import, {id, session}}}}, state) do
    with ^id <- Conversations.focused_id(state),
         {:ok, %Conversation{session: ^session, remote_session: nil}} <-
           Conversations.fetch(state, id) do
      SessionFollowUp.run(state, id, session, {:import, source})
    else
      _changed -> NoticeWorkflow.publish(state, "Session changed. Reopen Sessions.")
    end
  end

  def on_select(%Item{id: {_id, {:legacy_import, nil}}}, state),
    do: NoticeWorkflow.publish(state, "Open a local session, then reopen Sessions.")

  @doc "Reports a rejected explicit legacy copy."
  @spec imported(State.t(), {:error, term()}) :: State.t()
  def imported(state, {:error, :stale_session}),
    do: NoticeWorkflow.publish(state, "Conversation changed. Reopen Sessions.")

  def imported(state, {:error, reason}),
    do: NoticeWorkflow.publish(state, legacy_import_failure_message(reason))

  @spec legacy_import_failure_message(term()) :: String.t()
  defp legacy_import_failure_message({:legacy_import_persistence_failed, _reason}),
    do: "Could not save the imported history. The original legacy record remains unchanged."

  defp legacy_import_failure_message({:legacy_import_saved_but_restore_failed, _reason}),
    do:
      "The imported copy was saved but could not be opened. The original legacy record remains unchanged."

  defp legacy_import_failure_message(_reason),
    do: "Could not import legacy agent history. The original record remains unchanged."

  @spec conversation_candidates(Context.t(), :recent | :archived, integer()) :: [Item.t()]
  defp conversation_candidates(ctx, view, now) do
    task_states = Map.new(ctx.tasks, fn %{id: id, state: state} -> {id, state} end)

    for {id, %Conversation{session: session}} <- ctx.conversations,
        is_pid(session),
        {:ok, %{id: ^id} = meta} <- [session_metadata(session)],
        view == :recent or meta.archived? do
      task_state = Map.get(task_states, id)

      {sort_key(meta, task_state),
       %Item{
         id: {id, {:live, session}},
         label: format_label(meta),
         description: format_desc(meta, now),
         search_text: meta.first_prompt || "",
         annotation: live_annotation(meta, task_state),
         active: session == ctx.agent_session
       }}
    end
    |> Enum.sort_by(fn {key, _item} -> key end)
    |> Enum.map(fn {_key, item} -> item end)
  end

  @spec sort_key(Session.metadata(), String.t() | nil) :: {non_neg_integer(), integer()}
  defp sort_key(meta, task_state) do
    urgency = status_priority(meta.status, task_state)
    recency = -timestamp_sort_value(meta.last_message_at)
    {urgency, recency}
  end

  @spec status_priority(Session.status(), String.t() | nil) :: non_neg_integer()
  defp status_priority(status, task_state) do
    needs_you = Tokens.state_word(:needs_you)
    working = Tokens.state_word(:working)
    failed = Tokens.state_word(:failed)

    cond do
      task_state == needs_you -> 0
      status in [:thinking, :tool_executing] or task_state == working -> 1
      status == :error or task_state == failed -> 2
      true -> 3
    end
  end

  @spec timestamp_sort_value(DateTime.t() | nil) :: integer()
  defp timestamp_sort_value(%DateTime{} = dt), do: DateTime.to_unix(dt, :microsecond)
  defp timestamp_sort_value(_other), do: 0

  @spec session_metadata(pid()) :: {:ok, Session.metadata()} | :error
  defp session_metadata(pid) do
    # An attached daemon can predate the archive field in SessionMetadata.
    # minga:allow-blocking — Editor, sync Sessions candidates, one metadata read per attached conversation
    {:ok, Map.put_new(Session.metadata(pid), :archived?, false)}
  catch
    :exit, _ -> :error
  end

  @spec remote_candidates(integer()) :: [Item.t()]
  defp remote_candidates(now) do
    ConnectionManager.connected_nodes()
    |> Enum.filter(fn {_server_name, _node, status} -> status == :connected end)
    |> Enum.flat_map(&remote_sessions_for_node(&1, now))
  end

  @spec remote_sessions_for_node({String.t(), node(), atom()}, integer()) :: [Item.t()]
  defp remote_sessions_for_node({server_name, remote_node, _status}, now) do
    case SessionClient.list_sessions(remote_node) do
      {:ok, sessions} ->
        Enum.map(sessions, &remote_session_item(server_name, &1, now))

      {:error, reason} ->
        Minga.Log.warning(
          :distribution,
          "Failed to list sessions on #{server_name}: #{inspect(reason)}"
        )

        []
    end
  end

  @doc false
  @spec remote_session_item(String.t(), MingaAgent.RemoteAPI.session_info(), integer()) ::
          Item.t()
  def remote_session_item(server_name, info, now \\ System.os_time(:second))

  def remote_session_item(
        server_name,
        %{
          session_id: session_id,
          pid: remote_pid,
          token: token,
          details: {:available, meta}
        },
        now
      ) do
    %Item{
      id:
        {{:remote, server_name, session_id},
         {:remote, server_name, session_id, remote_pid, token}},
      label:
        "[#{server_name}] #{truncate_prompt(Map.get(meta, :title) || Map.get(meta, :first_prompt) || session_id)}",
      description: remote_description(meta, now),
      annotation: meta |> Map.fetch!(:status) |> Atom.to_string()
    }
  end

  def remote_session_item(
        server_name,
        %{
          session_id: session_id,
          pid: remote_pid,
          token: token,
          details: {:unavailable, reason}
        },
        _now
      ) do
    %Item{
      id:
        {{:remote, server_name, session_id},
         {:remote, server_name, session_id, remote_pid, token}},
      label: "[#{server_name}] #{session_id}",
      description: "Metadata unavailable (#{unavailable_reason_text(reason)})",
      annotation: "unavailable",
      search_text: session_id
    }
  end

  @spec remote_description(MingaAgent.RemoteAPI.SessionInfo.metadata(), integer()) ::
          String.t()
  defp remote_description(meta, now) do
    provider = Map.fetch!(meta, :provider_name)
    model = Map.fetch!(meta, :model_name)
    message_count = Map.fetch!(meta, :message_count)

    parts = [
      format_model_name(provider, model),
      Plural.count(message_count, "msg", "msgs")
    ]

    description = parts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")

    case Map.fetch!(meta, :created_at) do
      nil -> description
      %DateTime{} = at -> "#{description} · #{format_relative_age(at, now)}"
    end
  end

  @spec unavailable_reason_text(MingaAgent.SessionListing.unavailable_reason()) :: String.t()
  defp unavailable_reason_text(:timeout), do: "timed out"
  defp unavailable_reason_text(:unreachable), do: "session unreachable"
  defp unavailable_reason_text(:invalid_details), do: "invalid details"

  @spec archived_recovery?(SessionStore.recovery_entry()) :: boolean()
  defp archived_recovery?({:conversation, %{archived?: true}}), do: true
  defp archived_recovery?(_entry), do: false

  @spec archive_view?(Context.t()) :: boolean()
  defp archive_view?(%Context{picker_ui: %{context: %{archive_view: true}}}), do: true
  defp archive_view?(_ctx), do: false

  @spec archive_navigation(Context.t(), :recent | :archived) :: Item.t()
  defp archive_navigation(ctx, destination) do
    context = %{
      archive_view: destination == :archived,
      persisted_only: persisted_only?(ctx),
      session_store_dir: session_store_dir(ctx)
    }

    label =
      if destination == :archived,
        do: "Browse archived sessions",
        else: "Back to recent sessions"

    %Item{id: {:archive_navigation, context}, label: label}
  end

  @spec maybe_add_archive_navigation([Item.t()], [SessionStore.recovery_entry()], Context.t()) ::
          [Item.t()]
  defp maybe_add_archive_navigation(items, [], _ctx), do: items

  defp maybe_add_archive_navigation(items, _archived, ctx),
    do: insert_control(items, archive_navigation(ctx, :archived))

  @spec insert_control([Item.t()], Item.t()) :: [Item.t()]
  defp insert_control([], control), do: [control]
  defp insert_control([first | rest], control), do: [first, control | rest]

  @spec local_candidates(Context.t(), :recent | :archived, integer()) :: [Item.t()]
  defp local_candidates(ctx, view, now) do
    if persisted_only?(ctx) do
      []
    else
      conversations = conversation_candidates(ctx, view, now)
      if view == :recent, do: conversations ++ remote_candidates(now), else: conversations
    end
  end

  @spec merge_candidates(
          [Item.t()],
          [SessionStore.recovery_entry()],
          saved_origin() | nil,
          integer()
        ) ::
          [Item.t()]
  defp merge_candidates([], entries, origin, now),
    do: Enum.map(entries, &recovery_candidate(&1, origin, now))

  defp merge_candidates(live, [], _origin, _now), do: live

  defp merge_candidates(live, entries, origin, now) do
    live_ids = MapSet.new(live, fn %Item{id: {id, _}} -> id end)

    disk =
      for entry <- entries, not MapSet.member?(live_ids, recovery_id(entry)) do
        recovery_candidate(entry, origin, now)
      end

    live ++ disk
  end

  @spec recovery_id(SessionStore.recovery_entry()) :: String.t()
  defp recovery_id({:conversation, %{id: id}}), do: id
  defp recovery_id({:draft_only, id, _timestamp}), do: id

  @spec saved_origin(Context.t()) :: saved_origin() | nil
  defp saved_origin(%Context{conversations: conversations, agent_session: session})
       when is_pid(session) and node(session) == node() do
    Enum.find_value(conversations, fn
      {id, %Conversation{session: ^session, remote_session: nil}} -> {id, session}
      _other -> nil
    end)
  end

  defp saved_origin(_context), do: nil

  @spec recovery_candidate(SessionStore.recovery_entry(), saved_origin() | nil, integer()) ::
          Item.t()
  defp recovery_candidate({:conversation, meta}, origin, now) do
    %Item{
      id: {meta.id, {disk_candidate_kind(meta.continuation_kind), origin}},
      label: archive_label(meta.archived?, disk_label(meta)),
      description: disk_description(meta, now),
      annotation: format_turn_count(meta.turn_count),
      search_text: "#{meta.preview} #{meta.recent_messages}"
    }
  end

  defp recovery_candidate({:draft_only, id, timestamp}, origin, now) do
    %Item{
      id: {id, {:draft_only, origin}},
      label: "Unsent session draft",
      description: "No session yet · #{format_disk_timestamp(timestamp, now)}"
    }
  end

  @spec persisted_only?(Context.t()) :: boolean()
  defp persisted_only?(%Context{picker_ui: %{context: %{persisted_only: true}}}), do: true
  defp persisted_only?(_ctx), do: false

  @spec session_store_dir(Context.t()) :: String.t() | nil
  defp session_store_dir(%Context{picker_ui: %{context: %{session_store_dir: dir}}})
       when is_binary(dir), do: dir

  defp session_store_dir(_ctx), do: nil

  @spec disk_candidate_kind(:lossless | :legacy_reconstructed | :legacy_import_required) ::
          :disk | :legacy_import
  defp disk_candidate_kind(kind) when kind in [:lossless, :legacy_reconstructed], do: :disk
  defp disk_candidate_kind(:legacy_import_required), do: :legacy_import

  @spec disk_label(SessionStore.session_meta()) :: String.t()
  defp disk_label(%{continuation_kind: :legacy_import_required, title: title}),
    do: "[Legacy portable import] #{title}"

  defp disk_label(%{continuation_kind: :legacy_reconstructed, title: title}),
    do: "[Reconstructed continuation] #{title}"

  defp disk_label(meta), do: meta.title

  @spec disk_description(SessionStore.session_meta(), integer()) :: String.t()
  defp disk_description(meta, now) do
    continuation =
      case meta.continuation_kind do
        :lossless -> nil
        :legacy_reconstructed -> "reconstructed"
        :legacy_import_required -> "legacy import"
      end

    # Put the snippet before model/turns/time so head truncation keeps metadata visible.
    [
      sanitize_snippet(meta.recent_messages),
      continuation,
      format_model_name(meta.provider_name, meta.model_name),
      format_turn_count(meta.turn_count),
      format_disk_timestamp(meta.last_message_at, now)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  @spec format_label(Session.metadata()) :: String.t()
  defp format_label(meta) do
    archive_label(meta.archived?, truncate_prompt(meta.title || meta.first_prompt))
  end

  @spec archive_label(boolean(), String.t()) :: String.t()
  defp archive_label(true, label), do: "[Archived] #{label}"
  defp archive_label(false, label), do: label

  @spec live_annotation(Session.metadata(), String.t() | nil) :: String.t() | nil
  defp live_annotation(meta, task_state) do
    needs_you = Tokens.state_word(:needs_you)
    working = Tokens.state_word(:working)
    failed = Tokens.state_word(:failed)

    cond do
      task_state == needs_you -> "needs you"
      meta.status in [:thinking, :tool_executing] or task_state == working -> "working"
      meta.status == :error or task_state == failed -> "failed"
      true -> nil
    end
  end

  @spec format_desc(Session.metadata(), integer()) :: String.t()
  defp format_desc(meta, now) do
    age = format_relative_age(meta.last_message_at, now)

    cost =
      if meta.cost > 0 do
        "$#{Float.round(meta.cost * 1.0, 4)}"
      end

    [
      format_model_name(meta.provider_name, meta.model_name),
      format_turn_count(meta.turn_count),
      Plural.count(meta.message_count, "msg", "msgs"),
      cost,
      age
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  @spec format_model_name(String.t() | nil, String.t() | nil) :: String.t() | nil
  defp format_model_name(provider, model) do
    clean_provider = clean_text(provider)
    clean_model = clean_model_segment(model)

    case {clean_provider, clean_model} do
      {nil, nil} -> nil
      {p, nil} -> p
      {nil, m} -> ModelChoices.short_name(m)
      {p, m} -> "#{p}/#{ModelChoices.short_name(m)}"
    end
  end

  @spec clean_model_segment(String.t() | nil) :: String.t() | nil
  defp clean_model_segment(nil), do: nil

  defp clean_model_segment(model) when is_binary(model) do
    trimmed = String.trim(model)
    last = trimmed |> String.split("/") |> List.last()

    cond do
      trimmed == "" -> nil
      opaque_model_slug?(last) -> nil
      true -> trimmed
    end
  end

  @spec opaque_model_slug?(String.t() | nil) :: boolean()
  defp opaque_model_slug?(nil), do: true
  defp opaque_model_slug?(segment), do: String.match?(segment, ~r/^ms\d*_[A-Za-z0-9_-]{8,}$/)

  @spec sanitize_snippet(String.t()) :: String.t() | nil
  defp sanitize_snippet(text) when is_binary(text) do
    cleaned =
      text
      |> String.replace(~r/\[([^\]]+)\]\(file:\/\/\/[^)]*\)/, "\\1")
      |> String.replace(~r/file:\/\/\/\S+/, "")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    if cleaned == "", do: nil, else: cleaned
  end

  @spec clean_text(String.t() | nil) :: String.t() | nil
  defp clean_text(nil), do: nil

  defp clean_text(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  @spec format_disk_timestamp(String.t(), integer()) :: String.t()
  defp format_disk_timestamp(timestamp, now) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, dt, _offset} -> format_relative_age(dt, now)
      _ -> timestamp
    end
  end

  @spec format_relative_age(DateTime.t(), integer()) :: String.t()
  defp format_relative_age(%DateTime{} = dt, now),
    do: SwitcherSections.age(DateTime.to_unix(dt, :second), now)

  @spec format_turn_count(non_neg_integer()) :: String.t()
  defp format_turn_count(1), do: "1 turn"
  defp format_turn_count(count), do: "#{count} turns"

  @spec truncate_prompt(String.t() | nil) :: String.t()
  defp truncate_prompt(nil), do: "(new session)"
  defp truncate_prompt(""), do: "(new session)"

  defp truncate_prompt(text) do
    first_line = text |> String.split("\n") |> hd()

    if String.length(first_line) > 60 do
      String.slice(first_line, 0, 57) <> "..."
    else
      first_line
    end
  end
end
