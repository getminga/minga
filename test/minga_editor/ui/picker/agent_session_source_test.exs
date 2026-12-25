defmodule MingaEditor.UI.Picker.AgentSessionSourceTest do
  use ExUnit.Case, async: true

  alias MingaAgent.RemoteAPI.SessionInfo
  alias MingaAgent.SessionListing
  alias MingaAgent.SessionMetadata
  alias MingaAgent.SessionStore
  alias MingaAgent.Session.Continuation
  alias MingaAgent.TurnUsage
  alias MingaEditor.Agent.UIState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Search
  alias MingaEditor.State.Conversation
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Theme
  alias MingaEditor.Viewport
  alias MingaEditor.VimState
  alias MingaEditor.UI.Picker.AgentSessionSource

  test "renders unavailable remote metadata without invented session details" do
    info =
      "session-7"
      |> SessionListing.unavailable(self(), :timeout)
      |> SessionInfo.from_listing("token")

    item = AgentSessionSource.remote_session_item("build-host", info)

    assert item.label == "[build-host] session-7"
    assert item.description == "Metadata unavailable (timed out)"
    assert item.annotation == "unavailable"
    assert item.search_text == "session-7"
    refute item.description =~ "unknown"
  end

  test "preserves healthy remote session presentation" do
    now = ~U[2026-09-14 17:30:00Z]

    metadata = %SessionMetadata{
      id: "session-8",
      title: "Fix parser",
      model_name: "gpt-real",
      provider_name: "openai",
      created_at: now,
      last_message_at: now,
      message_count: 4,
      status: :thinking
    }

    info = SessionInfo.new("session-8", self(), "token", metadata)
    item = AgentSessionSource.remote_session_item("build-host", info, DateTime.to_unix(now) + 120)

    assert item.label == "[build-host] Fix parser"
    assert item.description == "openai/gpt-real · 4 msgs · 2 min"
    assert item.annotation == "thinking"
  end

  @tag :tmp_dir
  test "metadata from an older attached daemon keeps its live row in recents", %{tmp_dir: dir} do
    metadata =
      Map.delete(
        %SessionMetadata{
          id: "legacy-remote",
          title: "Remote task",
          model_name: "test-model",
          created_at: ~U[2026-11-01 00:00:00Z],
          last_message_at: ~U[2026-11-01 00:00:00Z]
        },
        :archived?
      )

    session =
      start_supervised!(
        {Task,
         fn ->
           for _request <- 1..2 do
             receive do
               {:"$gen_call", from, :metadata} -> GenServer.reply(from, metadata)
             end
           end
         end}
      )

    entry = Conversation.new("legacy-remote", UIState.new()) |> Conversation.attach(session)

    context = %{
      picker_context(dir, false)
      | conversations: %{entry.id => entry},
        agent_session: session,
        picker_ui: %{context: %{session_store_dir: dir}}
    }

    save_session("legacy-remote", "Saved copy", dir)

    copies =
      Enum.filter(AgentSessionSource.candidates(context), fn
        %Item{id: {"legacy-remote", _}} -> true
        _ -> false
      end)

    assert [%Item{id: {"legacy-remote", {:live, ^session}}, annotation: nil} = live] = copies
    assert live.label == "Remote task"
    assert live.active == true

    archived = %{context | picker_ui: %{context: %{session_store_dir: dir, archive_view: true}}}

    refute Enum.any?(AgentSessionSource.candidates(archived), fn item ->
             item.id == {"legacy-remote", {:live, session}}
           end)
  end

  @tag :tmp_dir
  test "archived saved conversations are findable without appearing in recent sessions", %{
    tmp_dir: dir
  } do
    save_session("archived-target", "Archived task", dir)
    save_session("recent-target", "Recent task", dir)
    assert :ok = SessionStore.set_archived("archived-target", true, dir, [])

    recent = AgentSessionSource.candidates(picker_context(dir, false))
    assert [%Item{label: "Recent task"}, %Item{label: "Browse archived sessions"}] = recent

    archived = AgentSessionSource.candidates(picker_context(dir, true))

    assert [
             %Item{label: "Back to recent sessions"},
             %Item{id: {"archived-target", {:disk, nil}}, label: "[Archived] Archived task"}
           ] = archived

    assert :ok = SessionStore.set_archived("archived-target", false, dir, [])

    assert Enum.sort(
             Enum.map(AgentSessionSource.candidates(picker_context(dir, false)), & &1.label)
           ) ==
             ["Archived task", "Recent task"]
  end

  @tag :tmp_dir
  test "picker title is Sessions and saved descriptions drop noisy slugs, costs, and file links",
       %{
         tmp_dir: dir
       } do
    assert AgentSessionSource.title() == "Sessions"

    assert %{title: "No sessions yet."} =
             AgentSessionSource.empty(%{total: 0, query: ""})

    assert :ok =
             SessionStore.save(
               %{
                 id: "clean-desc",
                 timestamp: "2026-11-01T14:30:00Z",
                 model_name: "ms2_qEu8niWKfN_ZPDoFxBrPYR4i8jLEyAqttZmTqs3XjBo",
                 provider_name: "openai",
                 messages: [
                   {:user, "Inspect keymap rules"},
                   {:assistant,
                    "Updated [rules.ex](file:///Users/dev/minga/lib/rules.ex) cleanly."}
                 ],
                 usage: TurnUsage.new(),
                 continuation: Continuation.new()
               },
               dir
             )

    assert [%Item{label: "Inspect keymap rules", description: desc}] =
             AgentSessionSource.candidates(picker_context(dir, false))

    refute desc =~ "lossless continuation"
    refute desc =~ "ms2_"
    refute desc =~ "$0.0"
    refute desc =~ "file:///"
    assert desc =~ "openai"
    assert desc =~ "1 turn"
  end

  @tag :tmp_dir
  test "live rows sort by urgency then recency and use Item.active instead of bullet prefixes", %{
    tmp_dir: dir
  } do
    s_idle =
      stub_session(%SessionMetadata{
        id: "idle-new",
        title: "Idle newest",
        model_name: "Claude Sonnet 4.6",
        provider_name: "anthropic",
        created_at: ~U[2026-11-01 12:00:00Z],
        last_message_at: ~U[2026-11-01 12:30:00Z],
        status: :idle,
        cost: 0.0
      })

    s_working =
      stub_session(%SessionMetadata{
        id: "working-mid",
        title: "Working mid",
        model_name: "Claude Sonnet 4.6",
        provider_name: "anthropic",
        created_at: ~U[2026-11-01 11:00:00Z],
        last_message_at: ~U[2026-11-01 11:30:00Z],
        status: :thinking,
        cost: 0.0
      })

    s_error =
      stub_session(%SessionMetadata{
        id: "error-old",
        title: "Failed task",
        model_name: "Claude Sonnet 4.6",
        provider_name: "anthropic",
        created_at: ~U[2026-11-01 10:00:00Z],
        last_message_at: ~U[2026-11-01 10:30:00Z],
        status: :error,
        cost: 0.0
      })

    conversations = %{
      "idle-new" => Conversation.new("idle-new", UIState.new()) |> Conversation.attach(s_idle),
      "working-mid" =>
        Conversation.new("working-mid", UIState.new()) |> Conversation.attach(s_working),
      "error-old" => Conversation.new("error-old", UIState.new()) |> Conversation.attach(s_error)
    }

    context = %{
      picker_context(dir, false)
      | conversations: conversations,
        agent_session: s_idle,
        picker_ui: %{context: %{session_store_dir: dir}}
    }

    items = AgentSessionSource.candidates(context)

    assert Enum.map(items, & &1.label) == ["Working mid", "Failed task", "Idle newest"]
    assert Enum.map(items, & &1.active) == [false, false, true]
    assert Enum.map(items, & &1.annotation) == ["working", "failed", nil]
    refute Enum.any?(items, &String.contains?(&1.description, "$0.0"))
  end

  @tag :tmp_dir
  test "saved untitled transcripts prefer the user prompt over a stored greeting while keeping custom titles",
       %{tmp_dir: dir} do
    assert :ok =
             SessionStore.save(
               %{
                 id: "greeting-untitled",
                 timestamp: "2026-11-01T14:30:00Z",
                 title: "Hello! How can I help you today?",
                 model_name: "test-model",
                 messages: [
                   {:assistant, "Hello! How can I help you today?"},
                   {:user, "Fix parser retry loop"}
                 ],
                 usage: TurnUsage.new(),
                 continuation: Continuation.new()
               },
               dir
             )

    assert :ok =
             SessionStore.save(
               %{
                 id: "custom-titled",
                 timestamp: "2026-11-01T14:31:00Z",
                 title: "Old greeting",
                 model_name: "test-model",
                 messages: [{:user, "Raw first prompt"}],
                 usage: TurnUsage.new(),
                 continuation: Continuation.new()
               },
               dir
             )

    assert {:ok, "Release review"} =
             SessionStore.rename_conversation("custom-titled", "Release review", dir, [])

    items = AgentSessionSource.candidates(picker_context(dir, false))
    by_id = Map.new(items, fn %Item{id: {id, _}} = item -> {id, item} end)

    assert by_id["greeting-untitled"].label == "Fix parser retry loop"
    assert by_id["custom-titled"].label == "Release review"
  end

  @tag :tmp_dir
  test "needs-you sessions sort ahead of newer working sessions", %{tmp_dir: dir} do
    s_waiting =
      stub_session(%SessionMetadata{
        id: "waiting-old",
        title: "Waiting approval",
        model_name: "Claude Sonnet 4.6",
        provider_name: "anthropic",
        created_at: ~U[2026-11-01 09:00:00Z],
        last_message_at: ~U[2026-11-01 09:05:00Z],
        status: :idle,
        cost: 0.0
      })

    s_working =
      stub_session(%SessionMetadata{
        id: "working-new",
        title: "Working newer",
        model_name: "Claude Sonnet 4.6",
        provider_name: "anthropic",
        created_at: ~U[2026-11-01 11:00:00Z],
        last_message_at: ~U[2026-11-01 11:30:00Z],
        status: :thinking,
        cost: 0.0
      })

    conversations = %{
      "waiting-old" =>
        Conversation.new("waiting-old", UIState.new()) |> Conversation.attach(s_waiting),
      "working-new" =>
        Conversation.new("working-new", UIState.new()) |> Conversation.attach(s_working)
    }

    context = %{
      picker_context(dir, false)
      | conversations: conversations,
        tasks: [
          %{
            id: "waiting-old",
            title: "Waiting approval",
            state: Minga.Design.Tokens.state_word(:needs_you)
          }
        ],
        picker_ui: %{context: %{session_store_dir: dir}}
    }

    items = AgentSessionSource.candidates(context)

    assert Enum.map(items, & &1.label) == ["Waiting approval", "Working newer"]
    assert Enum.map(items, & &1.annotation) == ["needs you", "working"]
  end

  @tag :tmp_dir
  test "sessions at the same clock time on different days show distinct relative ages", %{
    tmp_dir: dir
  } do
    now = DateTime.utc_now()
    one_hour_ago = DateTime.add(now, -3_600, :second)
    yesterday_same_time = DateTime.add(one_hour_ago, -86_400, :second)

    s_today =
      stub_session(%SessionMetadata{
        id: "today-session",
        title: "Today session",
        model_name: "Claude Sonnet 4.6",
        provider_name: "anthropic",
        created_at: one_hour_ago,
        last_message_at: one_hour_ago,
        status: :idle,
        cost: 0.0
      })

    s_yesterday =
      stub_session(%SessionMetadata{
        id: "yesterday-session",
        title: "Yesterday session",
        model_name: "Claude Sonnet 4.6",
        provider_name: "anthropic",
        created_at: yesterday_same_time,
        last_message_at: yesterday_same_time,
        status: :idle,
        cost: 0.0
      })

    conversations = %{
      "today-session" =>
        Conversation.new("today-session", UIState.new()) |> Conversation.attach(s_today),
      "yesterday-session" =>
        Conversation.new("yesterday-session", UIState.new()) |> Conversation.attach(s_yesterday)
    }

    context = %{
      picker_context(dir, false)
      | conversations: conversations,
        picker_ui: %{context: %{session_store_dir: dir}}
    }

    [today_item, yesterday_item] = AgentSessionSource.candidates(context)
    assert String.ends_with?(today_item.description, " · 1 h")
    assert String.ends_with?(yesterday_item.description, " · 1 d")
  end

  defp stub_session(metadata) do
    start_supervised!(
      {Task,
       fn ->
         receive do
           {:"$gen_call", from, :metadata} -> GenServer.reply(from, metadata)
         end
       end},
      id: {Task, metadata.id}
    )
  end

  defp save_session(id, title, dir) do
    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-11-01T00:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, title}],
                 usage: TurnUsage.new(),
                 continuation: Continuation.new()
               },
               dir
             )
  end

  defp picker_context(dir, archive_view?) do
    %Context{
      buffers: %Buffers{},
      editing: VimState.new(),
      search: %Search{},
      viewport: Viewport.new(24, 80),
      picker_ui: %{
        context: %{persisted_only: true, session_store_dir: dir, archive_view: archive_view?}
      },
      capabilities: %{},
      theme: Theme.get!(:catppuccin_frappe)
    }
  end
end
