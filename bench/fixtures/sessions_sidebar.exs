defmodule Minga.Bench.SessionsSidebarFixture do
  @moduledoc "Saved catalog metadata and a provider-free live approval tree for the Sessions Sidebar benchmark."

  alias Minga.Protocol.Opcodes
  alias MingaAgent.SessionCatalog
  alias MingaAgent.ToolApproval.{Offer, Preview, Public, Target}
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow, as: Sidebar
  alias MingaEditor.State.{Conversation, Conversations}

  @live_id "live-approval"
  @approval_title "Review live approval"
  @approval_key "session:#{@live_id}"
  @structured_list Opcodes.gui_structured_list()
  @extension_sidebar 7
  @sidebar_placement 1
  @children 24
  @timestamp "2026-08-12T12:00:00Z"

  @spec with_catalog(pos_integer(), (-> :ok)) :: :ok
  def with_catalog(size, fun) do
    # MIX_ENV=test supplies a fresh, private XDG root. Use this catalog rather
    # than another per-fixture path: ordinary frame capture reads the default
    # catalog's revision when checking whether a rebind is needed.
    config = System.fetch_env!("XDG_CONFIG_HOME")
    true = String.starts_with?(Path.basename(Path.dirname(config)), "minga-test-")
    dir = SessionCatalog.normalize_dir(nil)
    true = File.ls(dir) in [{:error, :enoent}, {:ok, []}]
    before = :ets.lookup(SessionCatalog, dir)
    sessions = Enum.map(1..size, &saved_metadata/1)
    payload = %{sessions: sessions, recoverable: Enum.map(sessions, &{:conversation, &1})}

    :sys.replace_state(SessionCatalog, fn state ->
      true = :ets.insert(state.table, {dir, {state.epoch, size}, payload})
      state
    end)

    try do
      fun.()
    after
      :sys.replace_state(SessionCatalog, fn state ->
        true = :ets.delete(state.table, dir)
        true = :ets.insert(state.table, before)
        state
      end)
    end
  end

  defp saved_metadata(i) do
    id = "saved-#{String.pad_leading(Integer.to_string(i), 5, "0")}"
    prefix = if rem(i, 2) == 0, do: "Quartz", else: "Maple"
    title = "#{prefix} saved session #{id}"

    %{
      id: id,
      timestamp: @timestamp,
      last_message_at: @timestamp,
      title: title,
      custom_title: nil,
      archived?: false,
      project_path: nil,
      model_name: "fixture-model",
      provider_name: "native",
      preview: title,
      recent_messages: [],
      message_count: 2,
      turn_count: 1,
      cost: 0.0,
      continuation_kind: :resumable
    }
  end

  @spec live(integer()) :: map()
  def live(bucket) do
    # Give timestamp updates headroom on both sides of the fixed sampled minute.
    now = bucket * 60_000 - 1000

    [approval, first, second | children] =
      pids = for _ <- 1..(@children + 3), do: spawn(&fixture_session/0)

    target = Target.new(@live_id, "fixture-call", "fixture-request")
    preview = Preview.new(:command, "mix test", ["mix test"])
    offer = Public.new(target, "shell", %{"command" => "mix test"}, preview, %Offer{})

    tasks =
      Tasks.new()
      |> Tasks.follow(approval, now - 64_000, session_id: @live_id, title: @approval_title)
      |> Tasks.observe(approval, {:approval_pending, offer}, now - 64_000)
      |> Tasks.follow(first, now - 1, title: "Quartz working fixture one")
      |> Tasks.observe(first, {:status_changed, :thinking}, now - 1)
      |> Tasks.follow(second, now - 2, title: "Maple working fixture two")
      |> Tasks.observe(second, {:status_changed, :thinking}, now - 2)

    tasks =
      children
      |> Enum.with_index(1)
      |> Enum.reduce(tasks, fn {pid, i}, tasks ->
        Tasks.follow(tasks, pid, now, title: "Worker #{i}", parent: approval)
      end)

    %{
      pids: pids,
      working: [first, second],
      filter_key: "live:#{inspect(first)}",
      parent_key: @approval_key,
      conversation: @live_id |> Conversation.new(UIState.new()) |> Conversation.attach(approval),
      tasks: tasks
    }
  end

  defp fixture_session do
    receive do
      :stop -> :ok
    end
  end

  @spec stop(map()) :: :ok
  def stop(fixture), do: Enum.each(fixture.pids, &send(&1, :stop))

  @spec seed(MingaEditor.State.t(), map()) :: MingaEditor.State.t()
  def seed(editor, fixture) do
    put_in(editor.agent_connection.tasks, fixture.tasks)
    |> Conversations.open(fixture.conversation)
  end

  @spec open(MingaEditor.State.t(), map(), atom()) :: MingaEditor.State.t()
  def open(editor, fixture, scenario) do
    key = if scenario == :filter, do: fixture.filter_key, else: fixture.parent_key
    {_version, saved} = SessionCatalog.snapshot()
    # This is first sidebar open against an already-loaded catalog, not a
    # filesystem scan. Normal Editor rebind/Renderer projection still use ETS.
    opened =
      editor
      |> Sidebar.open(selected_key: key, remote_sessions: [], saved_sessions: saved)
      |> Sidebar.rebind_if_catalog_stale()

    sidebar = Sidebar.state(opened)

    {row, "section:earlier"} =
      Enum.find(sidebar.offered_rows, fn {_, key} -> key == "section:earlier" end)

    Sidebar.handle_surface_action(opened, sidebar.offer, "toggle", row)
  end

  @spec verify_activation(pid(), [binary()], pos_integer(), timeout()) :: %{
          offer: pos_integer(),
          row_id: pos_integer()
        }
  def verify_activation(editor, commands, instance, timeout) do
    {offer, row} = Enum.find_value(commands, &approval_offer(&1, instance))
    true = row > 0 and offer > 0
    nil = editor |> :sys.get_state(timeout) |> Conversations.focused_id()

    send(
      editor,
      {:minga_input, {:gui_action, {:surface_action, @extension_sidebar, offer, "visit", row}}}
    )

    @live_id = editor |> :sys.get_state(timeout) |> Conversations.focused_id()
    %{offer: offer, row_id: row}
  end

  # Decode just the resident row identity needed by the probe, following the
  # gui_structured_list header and row layout in docs/protocol_schema.toml.
  defp approval_offer(<<@structured_list, len::32, payload::binary-size(len)>>, instance) do
    case payload do
      <<@extension_sidebar, ^instance::64, @sidebar_placement, offer::64, _focused, _flags,
        _status, rest::binary>> ->
        <<_height, _selected::64, _current::64, _marked::64, _anchor::64, _resume::32,
          _scroll::32, rest::binary>> = skip_strings(rest, [16])

        <<hints, rest::binary>> = skip_strings(rest, [16, 16, 16])
        <<controls, rest::binary>> = skip_array(rest, hints, &skip_strings(&1, [8, 16, 8, 16]))
        <<_banner_id::64, _tone, rest::binary>> = skip_array(rest, controls, &skip_control/1)
        rest = skip_strings(rest, [16, 8, 16, 8, 16, 16])
        <<_selected_action, actions, rest::binary>> = rest

        <<1, _first_retained::64, count::32, rows::binary>> =
          skip_array(rest, actions, &skip_strings(&1, [8, 16, 16]))

        {offer, approval_row(rows, count)}

      _other_surface ->
        nil
    end
  end

  defp approval_offer(_command, _instance), do: nil

  defp approval_row(_rows, 0),
    do: raise("live approval not present in the committed Sessions Sidebar")

  defp approval_row(
         <<id::64, _parent::64, _depth, _glyph, _tone, _flags, icon_size,
           _icon::binary-size(icon_size), title_size::32, title::binary-size(title_size),
           rest::binary>>,
         count
       ) do
    if title == @approval_title do
      id
    else
      <<samples, rest::binary>> = skip_strings(rest, [32, 32, 16])
      <<_samples::binary-size(samples * 2), actions, rest::binary>> = rest
      approval_row(skip_array(rest, actions, &skip_control/1), count - 1)
    end
  end

  defp skip_strings(rest, []), do: rest

  defp skip_strings(rest, [width | widths]) do
    <<len::size(width), _string::binary-size(len), rest::binary>> = rest
    skip_strings(rest, widths)
  end

  defp skip_array(rest, 0, _skip), do: rest
  defp skip_array(rest, count, skip), do: skip_array(skip.(rest), count - 1, skip)

  defp skip_control(<<_kind, rest::binary>>) do
    <<_tone, _flags, rest::binary>> = skip_strings(rest, [8, 16, 16, 8, 16])
    rest
  end
end
