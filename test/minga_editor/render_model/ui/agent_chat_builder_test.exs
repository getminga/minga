defmodule MingaEditor.RenderModel.UI.AgentChatBuilderTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.PromptBuffer
  alias Minga.Test.TranscriptFixture
  alias MingaEditor.Agent.StartFailure
  alias MingaEditor.Agent.StartRequest
  alias MingaEditor.Agent.UIState
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Session.Transcript, as: SourceTranscript
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.{Range, Reference}
  alias MingaAgent.ToolApproval
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaAgent.ToolApproval.Target, as: ApprovalTarget
  alias MingaAgent.ToolCall
  alias Minga.Config.Options
  alias Minga.Editing.Scroll
  alias Minga.Extension.Publication
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Text
  alias MingaEditor.Extension.PanelOffers
  alias Minga.Frontend.Adapter.GUI.AgentChatEncoder
  alias Minga.Frontend.Adapter.GUI.AgentChatMessageCodec
  alias Minga.Frontend.Adapter.GUI.AgentTranscriptEncoder
  alias Minga.Frontend.Adapter.GUI.Caches
  alias MingaEditor.Agent.SemanticUI.Registry, as: SemanticUIRegistry
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Layout
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.Renderer.TranscriptUpdate
  alias MingaEditor.RenderPipeline.TestHelpers
  alias Minga.RenderModel.UI.AgentChat.ApprovalView
  alias Minga.RenderModel.UI.AgentChat.MarkdownBlock
  alias Minga.RenderModel.UI.AgentChat.StartRemedy
  alias Minga.RenderModel.UI.AgentChat.ToolCallView
  alias MingaEditor.UI.Theme
  alias MingaEditor.RenderModel.UI.AgentChatBuilder
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Appearance
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.Window

  @retry_remedy %StartRemedy{kind: :retry, label: "Retry", key_hint: "r"}
  @new_session_remedy %StartRemedy{kind: :retry, label: "Start new session", key_hint: "r"}

  test "visible pending discovery does not claim a missing model" do
    session = fake_session_pid()
    panel = synced_panel([]) |> Panel.set_model_name("unknown")

    for readiness <- [:checking, :configured] do
      model =
        context(session, Panel.set_credential_readiness(panel, readiness))
        |> AgentChatBuilder.build()

      assert model.visible?
      assert model.model_name == "Resolving model…"
    end
  end

  test "a stopped turn with no reported model does not claim model discovery" do
    session = fake_session_pid()
    panel = synced_panel([]) |> Panel.set_model_name("unknown")

    agent =
      %AgentState{}
      |> AgentState.set_status(:stopped)
      |> AgentState.project_continue_target(session, {"session-A", "stopped-request"})

    model = context(session, panel, agent: agent) |> AgentChatBuilder.build()
    assert model.status == :stopped
    assert model.model_name == "Model unknown"
    assert model.continue_target == {"session-A", "stopped-request"}
    assert model.stop_target == nil

    for {panel, expected} <- [
          {Panel.set_model_name(panel, "gpt-6"), "gpt-6"},
          {Panel.set_credential_readiness(panel, :unconfigured), "No model configured"},
          {Panel.project_model_problem(panel, "Resolving model…"), "Resolving model…"}
        ] do
      assert context(session, panel, agent: agent)
             |> AgentChatBuilder.build()
             |> Map.fetch!(:model_name) ==
               expected
    end
  end

  describe "model identity" do
    test "a contributed route selection names the route's display name as its provider" do
      selection =
        ModelSelectionFixture.selection(
          request_provider: :contributed,
          origin: {:contributed, "claude_bridge", "haiku"},
          model_provider: "claude_bridge",
          model_id: "haiku",
          route_id: "claude_bridge/haiku",
          display_name: "Claude Haiku",
          provider_label: "Claude (subscription)"
        )

      assert built_model_name(selection) == "Claude (subscription):Claude Haiku"
    end

    test "a built-in selection names its catalog provider" do
      selection =
        ModelSelectionFixture.selection(
          request_provider: :anthropic,
          model_id: "claude-sonnet-4-5",
          display_name: "Claude Sonnet 4.5",
          provider_label: "Anthropic"
        )

      assert built_model_name(selection) == "Anthropic:Claude Sonnet 4.5"
    end

    test "the model pill reads the short model name and the level it runs at" do
      selection =
        ModelSelectionFixture.selection(
          request_provider: :anthropic,
          model_id: "claude-sonnet-5",
          display_name: "Claude Sonnet 5",
          provider_label: "Anthropic",
          reasoning: %{effort: "low", options: ["off", "low", "high"]}
        )

      assert built(selection).model_pill == "Sonnet 5 · Low"
    end

    test "a route display name containing the frontend separator is not split" do
      selection =
        ModelSelectionFixture.selection(
          request_provider: :contributed,
          origin: {:contributed, "bridge", "haiku"},
          model_provider: "bridge",
          model_id: "haiku",
          route_id: "bridge/haiku",
          display_name: "Claude Haiku",
          provider_label: "Bridge: Claude"
        )

      assert built_model_name(selection) == "Claude Haiku"
    end
  end

  describe "the conversation pane's label" do
    test "is absent while the conversation fills the window, and follows focus once the layout labels its pane" do
      ctx = context(fake_session_pid(), synced_panel([]))
      assert %{pane_label: nil, pane_target: {1, _}} = AgentChatBuilder.build(ctx)

      chat = Map.fetch!(ctx.layout.window_layouts, 1)
      labelled = Map.put(chat, :file_label, {0, 41, 39, 1})
      ctx = %{ctx | layout: %{ctx.layout | window_layouts: %{1 => labelled}}}

      assert AgentChatBuilder.build(%{ctx | windows: %{ctx.windows | active: 1}}).pane_label ==
               :focused

      assert AgentChatBuilder.build(%{ctx | windows: %{ctx.windows | active: 2}}).pane_label ==
               :unfocused

      headered = Map.put(chat, :pane_header, true)
      gui_ctx = %{ctx | layout: %{ctx.layout | window_layouts: %{1 => headered}}}

      focused_model = AgentChatBuilder.build(%{gui_ctx | windows: %{gui_ctx.windows | active: 1}})
      assert focused_model.pane_label == :focused
      assert {1, _} = focused_model.pane_target

      unfocused_model =
        AgentChatBuilder.build(%{gui_ctx | windows: %{gui_ctx.windows | active: 2}})

      assert unfocused_model.pane_label == :unfocused
      assert {1, _} = unfocused_model.pane_target
    end
  end

  describe "a model change waiting for the next request" do
    test "names the waiting model and level while the header keeps the ones in use" do
      current =
        ModelSelectionFixture.selection(
          display_name: "GPT",
          reasoning: %{effort: "medium", options: ["low", "medium", "high"]}
        )

      {:ok, high} = MingaAgent.ModelSelection.with_reasoning(current, "high")

      switched =
        ModelSelectionFixture.selection(
          model_id: "sonnet",
          display_name: "Sonnet 4.5",
          reasoning: %{effort: "low", options: ["low", "high"]}
        )

      assert {"GPT", "medium", nil} = built_header(current, nil)
      assert {"GPT", "medium", "Next request: thinking high"} = built_header(current, high)

      assert {"GPT", "medium", "Next request: Sonnet 4.5 · thinking low"} =
               built_header(current, switched)
    end
  end

  describe "thinking options" do
    test "an extension model offers the levels it reported, named for the header's menu" do
      session = fake_session_pid()

      connection = %ConnectionSnapshot{
        target: ConnectionTarget.new(session, "model-identity", nil, make_ref()),
        credential_readiness: :configured,
        model_selection: nil,
        provider_id: "antigravity",
        provider_display_name: "Antigravity",
        provider_model_name: "gemini-4-neon",
        provider_model_label: "Gemini 4 Neon",
        provider_thinking_level: "xhigh",
        provider_thinking_levels: ["low", "xhigh"],
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }

      model =
        context(session, synced_panel([]), connection: connection) |> AgentChatBuilder.build()

      assert model.model_name == "Gemini 4 Neon"
      assert model.thinking_level == "xhigh"
      assert model.thinking_options == [{"low", "Low"}, {"xhigh", "XHigh"}]
    end

    test "an extension level picked during a turn is named as the next request's, not the current one" do
      session = fake_session_pid()

      connection = %ConnectionSnapshot{
        target: ConnectionTarget.new(session, "model-identity", nil, make_ref()),
        credential_readiness: :configured,
        model_selection: nil,
        provider_id: "antigravity",
        provider_display_name: "Antigravity",
        provider_model_name: "gemini-4-neon",
        provider_model_label: "Gemini 4 Neon",
        provider_thinking_level: "low",
        provider_queued_thinking_level: "xhigh",
        provider_thinking_levels: ["low", "xhigh"],
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }

      model =
        context(session, synced_panel([]), connection: connection) |> AgentChatBuilder.build()

      assert {"Gemini 4 Neon", "low", "Next request: thinking xhigh"} =
               {model.model_name, model.thinking_level, model.pending_model_change}
    end

    test "a catalog model offers its reasoning options" do
      session = fake_session_pid()

      selection =
        ModelSelectionFixture.selection(
          reasoning: %{effort: "medium", options: ["low", "medium"]}
        )

      connection = %ConnectionSnapshot{
        target: ConnectionTarget.new(session, "model-identity", nil, make_ref()),
        credential_readiness: :configured,
        model_selection: selection,
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }

      model =
        context(session, synced_panel([]), connection: connection) |> AgentChatBuilder.build()

      assert model.thinking_options == [{"low", "Low"}, {"medium", "Medium"}]
    end
  end

  defp built_header(selection, queued) do
    session = fake_session_pid()

    connection =
      %ConnectionSnapshot{
        target: ConnectionTarget.new(session, "model-identity", nil, make_ref()),
        credential_readiness: :configured,
        model_selection: selection,
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }
      |> ConnectionSnapshot.project_queued_selection(queued)

    model = context(session, synced_panel([]), connection: connection) |> AgentChatBuilder.build()
    {model.model_name, model.thinking_level, model.pending_model_change}
  end

  defp built_model_name(selection), do: built(selection).model_name

  defp built(selection) do
    session = fake_session_pid()

    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(session, "model-identity", nil, make_ref()),
      credential_readiness: :configured,
      model_selection: selection,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    AgentChatBuilder.build(context(session, synced_panel([]), connection: connection))
  end

  describe "a failed start" do
    test "presents its cause and the one remedy with the key the Agent scope binds" do
      session = fake_session_pid()
      request = StartRequest.default()

      provider_connection = %ConnectionSnapshot{
        target: ConnectionTarget.new(session, "session", nil, make_ref()),
        credential_readiness: :configured,
        model_selection: nil,
        provider_phase: :terminal_failure,
        operation: :idle,
        problem: {:provider, :startup_failed}
      }

      for {failure, remedy} <- [
            {StartFailure.catalog_unavailable(request), @retry_remedy},
            {StartFailure.timed_out(request), @retry_remedy},
            {StartFailure.session_error(:boom, request), @retry_remedy},
            {StartFailure.provider_startup_failed(provider_connection), @retry_remedy},
            {StartFailure.session_crashed(self()), @new_session_remedy},
            {StartFailure.session_crashed(remote_pid()), nil},
            {StartFailure.missing_credentials(),
             %StartRemedy{kind: :set_up_provider, label: "Set up provider", key_hint: "r"}}
          ] do
        model =
          context(session, synced_panel([]), lifecycle: {:failed, failure})
          |> AgentChatBuilder.build()

        assert model.lifecycle == {:failed, failure.message, remedy}
      end
    end

    test "the key hint names the key that works where focus is" do
      session = fake_session_pid()
      failure = StartFailure.timed_out(StartRequest.default())

      for {model, focused?, hint} <- [
            {:vim, false, "r"},
            {:vim, true, "Enter"},
            {:cua, false, "Enter"},
            {:cua, true, "Enter"}
          ] do
        panel = %{synced_panel([]) | input_focused: focused?}
        ctx = context(session, panel, lifecycle: {:failed, failure})
        ctx = put_in(ctx.intent.frame.editing_model, model)

        assert %{lifecycle: {:failed, _message, %StartRemedy{key_hint: ^hint}}} =
                 AgentChatBuilder.build(ctx)
      end
    end

    test "the notice headline is the lifecycle's own and the draft note names the bound new-session key" do
      session = fake_session_pid()
      request = StartRequest.default()
      saved = "Your draft is saved. SPC a n starts a new session."

      for editing_model <- [:vim, :cua],
          {lifecycle, headline, note} <- [
            {{:conversation, session}, "", ""},
            {:starting, "Starting Agent", ""},
            {:unavailable, "No active Agent session", saved},
            {{:failed, StartFailure.timed_out(request)}, "Agent could not start", saved},
            {{:failed, StartFailure.session_crashed(self())}, "Agent session stopped", saved},
            {{:failed, StartFailure.session_crashed(remote_pid())}, "Agent session stopped",
             saved},
            {{:failed, StartFailure.missing_credentials()}, "Agent needs setup", saved}
          ] do
        ctx = context(session, synced_panel([]), lifecycle: lifecycle)
        ctx = put_in(ctx.intent.frame.editing_model, editing_model)

        assert %{lifecycle_headline: ^headline, draft_note: ^note} = AgentChatBuilder.build(ctx),
               "#{editing_model} #{inspect(lifecycle)}"
      end
    end

    test "the draft note is shown only where a composer is visible" do
      session = fake_session_pid()
      ctx = context(session, synced_panel([]), lifecycle: :unavailable)
      no_rows = put_in(ctx.prompt.projection.visible_rows, 0)

      assert %{draft_note: ""} = AgentChatBuilder.build(no_rows)

      assert %{lifecycle_headline: "Agent unavailable", draft_note: ""} =
               AgentChatBuilder.build(%{ctx | prompt: nil})
    end

    test "chat status needs the user only after a failed start" do
      session = fake_session_pid()
      failure = StartFailure.timed_out(StartRequest.default())
      errored = AgentState.set_error(%AgentState{}, "provider exploded")

      for {lifecycle, agent, status} <- [
            {:starting, %AgentState{}, :idle},
            {:unavailable, %AgentState{}, :idle},
            {{:failed, failure}, %AgentState{}, :needs_you},
            {{:failed, failure}, errored, :needs_you},
            {{:conversation, session}, errored, :error}
          ] do
        model =
          context(session, synced_panel([]), lifecycle: lifecycle, agent: agent)
          |> AgentChatBuilder.build()

        assert model.status == status, "#{inspect(lifecycle)} -> #{model.status}"
      end
    end

    test "the header never reads Resolving model after a failed start" do
      session = fake_session_pid()
      failure = StartFailure.timed_out(StartRequest.default())

      model =
        context(session, synced_panel([]), lifecycle: {:failed, failure})
        |> AgentChatBuilder.build()

      refute model.model_name =~ "Resolving"
    end
  end

  test "a missing composer has a reason instead of hiding the chat" do
    session = fake_session_pid()
    ctx = context(session, synced_panel([{:assistant, "ready"}]))

    assert %{visible?: true, lifecycle: :conversation} = AgentChatBuilder.build(ctx)

    assert %{
             visible?: true,
             lifecycle: {:failed, "The composer is unavailable." <> _, nil},
             prompt_visible_rows: 0
           } = AgentChatBuilder.build(%{ctx | prompt: nil})

    assert Process.info(session, :messages) == {:messages, []}
  end

  test "build/1 sends cached display message pairs to resident agent transcript" do
    session = fake_session_pid()
    old_message = {:assistant, "old pinned"}
    hidden_message = {:user, "hidden"}
    visible_message = {:assistant, "visible"}
    message_ids = [{101, old_message}, {102, hidden_message}, {103, visible_message}]

    panel =
      synced_panel([old_message, hidden_message, visible_message],
        display_start_index: 2,
        message_ids: message_ids,
        pinned_ids: MapSet.new([101]),
        styled_messages: [nil, nil, nil, nil]
      )

    model =
      context(session, panel)
      |> AgentChatBuilder.build()

    assert model.visible?

    summaries = Enum.map(model.resident_messages, &message_summary/1)

    assert [
             {101, :assistant, "old pinned"},
             {_, :system, "── pinned ──"},
             {_, :system, "── 2 earlier messages hidden ──"},
             {103, :assistant, "visible"}
           ] = summaries

    refute {:user, "hidden"} in Enum.map(summaries, fn {_id, type, text} -> {type, text} end)
  end

  describe "prompt completion" do
    defp completion(comp) do
      session = fake_session_pid()
      panel = %{synced_panel([]) | mention_completion: comp}
      context(session, panel) |> AgentChatBuilder.build() |> Map.fetch!(:prompt_completion)
    end

    defp mention(paths, selected),
      do: %{
        prefix: "",
        all_files: paths,
        candidates: paths,
        selected: selected,
        anchor_line: 0,
        anchor_col: 0
      }

    test "a file mention sends at most eight rows that keep the selection in view" do
      paths = for i <- 1..20, do: "lib/dir_#{i}/file_#{i}.ex"

      first = completion(mention(paths, 0))
      assert Enum.count(first.candidates) == 8
      assert first.selected == 0
      assert hd(first.candidates).id == "lib/dir_1/file_1.ex"

      moved = completion(mention(paths, 12))
      assert Enum.count(moved.candidates) == 8
      assert Enum.at(moved.candidates, moved.selected).id == "lib/dir_13/file_13.ex"
      assert moved.selected == 7
    end

    test "the inline model chooser encodes eight fully highlighted gateway IDs" do
      alias MingaAgent.{ModelCandidate, ModelSelection}
      alias MingaAgent.ModelSelection.Route
      alias MingaEditor.Agent.SlashCommand

      id = String.duplicate("x", 255)

      models =
        for gateway <- 1..9 do
          name = "gateway-#{gateway}"

          selection =
            ModelSelectionFixture.selection(
              request_provider: :contributed,
              origin: {:contributed, name, id},
              model_provider: name,
              model_id: id,
              route_id: Route.contributed_id(name, id)
            )

          ModelCandidate.new(selection, [], nil, %{
            display_name: name,
            status: MingaAgent.InferenceRoute.Status.unknown()
          })
        end

      rows =
        SlashCommand.model_completion_candidates(
          "model " <> id,
          SlashCommand.model_entries(models)
        )

      expected = "model " <> ModelSelection.id(Enum.fetch!(models, 8).selection)

      panel = %{
        synced_panel([])
        | mention_completion: %{
            candidates: Enum.map(rows, & &1.insert),
            slash_candidates: Enum.map(rows, &{&1.label, &1.description}),
            slash_presentation: Enum.map(rows, &Map.take(&1, [:tag, :group, :matches])),
            selected: 8,
            anchor_col: 0,
            anchor_line: 0,
            total: 9
          }
      }

      model = context(fake_session_pid(), panel) |> AgentChatBuilder.build()
      assert %{candidates: candidates, selected: index, note: "+1 more"} = model.prompt_completion
      assert [_, _, _, _, _, _, _, _] = candidates
      assert %{id: ^expected, name: ^id, matches: positions} = Enum.at(candidates, index)
      assert positions == Enum.to_list(0..254)

      {packet, _caches} = AgentChatEncoder.encode(model, Caches.new())
      assert :binary.match(packet, expected) != :nomatch
      assert byte_size(packet) < 10_000
    end

    test "a file row leads with the file name and follows with its directory" do
      [nested, root] =
        completion(mention(["macos/Sources/Views/Agent/AgentPromptView.swift", "mix.exs"], 0)).candidates

      assert nested.name == "AgentPromptView.swift"
      assert nested.detail == "macos/Sources/Views/Agent"
      assert nested.id == "macos/Sources/Views/Agent/AgentPromptView.swift"
      assert {root.name, root.detail, root.id} == {"mix.exs", "", "mix.exs"}
    end

    test "rows carry why they ranked, folders end in a slash, and a cut-off list says how many more" do
      alias MingaEditor.Agent.MentionCompletion
      alias MingaEditor.Agent.MentionRanking.Signals

      files = for i <- 1..30, do: "lib/f#{i}.ex"

      signals = %Signals{
        open: ["lib/f1.ex"],
        touched: ["lib/f2.ex"],
        edited: MapSet.new(["lib/f2.ex"]),
        changed: MapSet.new(["lib/f3.ex"])
      }

      model =
        files
        |> MentionCompletion.new(signals, 0, 0)
        |> MentionCompletion.update_prefix("f")
        |> completion()

      assert Enum.count(model.candidates) == 8
      assert model.note == "+22 more"
      tags = Map.new(model.candidates, &{&1.id, &1.tag})
      assert {tags["lib/f1.ex"], tags["lib/f2.ex"], tags["lib/f3.ex"]} == {"open", "edited", "M"}

      folder =
        files
        |> MentionCompletion.new(signals, 0, 0)
        |> MentionCompletion.update_prefix("lib")
        |> completion()

      assert [%{id: "lib/", name: "lib/", detail: ""}] = folder.candidates
      assert folder.note == ""
    end

    test "a bare @ with nothing likely says to type" do
      alias MingaEditor.Agent.MentionCompletion
      alias MingaEditor.Agent.MentionRanking.Signals

      model = ["lib/a.ex"] |> MentionCompletion.new(%Signals{}, 0, 0) |> completion()
      assert model.candidates == []
      assert model.note == "Type to search files"
    end

    test "slash rows show the label and description and insert the command" do
      inserts = for i <- 1..12, do: "cmd#{i}"

      comp =
        inserts
        |> mention(10)
        |> Map.put(:slash_candidates, Enum.map(inserts, &{"/" <> &1, "Run " <> &1}))

      model = completion(comp)
      assert model.type == :slash
      assert Enum.count(model.candidates) == 8
      selected = Enum.at(model.candidates, model.selected)
      assert {selected.id, selected.name, selected.detail} == {"cmd11", "/cmd11", "Run cmd11"}
    end

    test "a slash row carries its tag, group and matched letters" do
      comp =
        ["thinking off", "thinking low"]
        |> mention(0)
        |> Map.merge(%{
          prefix: "thinking ",
          slash_candidates: [{"off", "No additional reasoning effort"}, {"low", "Low"}],
          slash_presentation: [
            %{tag: "", group: "Thinking · Sonnet", matches: []},
            %{tag: "current", group: "Thinking · Sonnet", matches: [0]}
          ]
        })

      assert [
               %{name: "off", tag: "", group: "Thinking · Sonnet", matches: []},
               %{name: "low", tag: "current", group: "Thinking · Sonnet", matches: [0]}
             ] = completion(comp).candidates
    end

    test "a file row highlights the typed letters in its name, using the last segment of a folder query" do
      alias MingaEditor.Agent.MentionCompletion
      alias MingaEditor.Agent.MentionRanking.Signals

      files = ["lib/minga_agent/retry.ex", "lib/minga_agent/credentials/secret_store.ex"]
      opened = MentionCompletion.new(files, %Signals{}, 0, 0)

      rows =
        opened
        |> MentionCompletion.update_prefix("ret")
        |> completion()
        |> Map.fetch!(:candidates)

      assert %{matches: [0, 1, 2]} = Enum.find(rows, &(&1.name == "retry.ex"))
      assert %{matches: [3, 4, 5]} = Enum.find(rows, &(&1.name == "secret_store.ex"))

      rows =
        opened
        |> MentionCompletion.update_prefix("lib/minga_agent/re")
        |> completion()
        |> Map.fetch!(:candidates)

      assert %{matches: [0, 1]} = Enum.find(rows, &(&1.name == "retry.ex"))
    end

    test "while the popup is open the composer's border names the popup's keys, not send" do
      session = fake_session_pid()
      comp = mention(["lib/a.ex", "lib/b.ex"], 0)

      panel = %{
        synced_panel([{:assistant, "hi"}])
        | input_focused: true,
          mention_completion: comp
      }

      model = context(session, panel) |> AgentChatBuilder.build()

      assert model.composer_hints == [
               {"↑↓", "move"},
               {"⇥", "select"},
               {"↩", "attach"},
               {"esc", "close"}
             ]

      commands = Map.put(comp, :slash_candidates, [{"clear", "Start"}, {"compact", "Summarise"}])

      model =
        context(session, %{panel | mention_completion: commands}) |> AgentChatBuilder.build()

      assert model.composer_hints == [{"↑↓", "move"}, {"⇥", "select"}, {"esc", "close"}]
    end

    test "surfaces unresolved mentions in composer_hints while ignoring backticks and expanding locked pills" do
      session = fake_session_pid()

      {:ok, id, mentions} =
        MingaAgent.DraftFileMentions.add(
          MingaAgent.DraftFileMentions.new(),
          "lib/minga/buffer/author.ex"
        )

      marker = MingaAgent.DraftFileMentions.marker(id)

      {:ok, buf} =
        Minga.Buffer.start_link(
          content: "see #{marker} and `@ignored.ex` and @lib/minga/author.ex"
        )

      unresolved_panel = %{
        synced_panel([{:assistant, "hi"}])
        | input_focused: true,
          prompt_buffer: buf,
          draft_file_mentions: mentions,
          mention_statuses: %{"lib/minga/author.ex" => :invalid}
      }

      model = context(session, unresolved_panel) |> AgentChatBuilder.build()

      assert model.prompt ==
               "see @lib/minga/buffer/author.ex and `@ignored.ex` and @lib/minga/author.ex"

      assert {"@lib/minga/author.ex", "not in catalog, checked on send"} in model.composer_hints
      refute Enum.any?(model.composer_hints, fn {k, _} -> k == "@ignored.ex" end)

      unchecked_panel = %{unresolved_panel | mention_statuses: %{}}
      unchecked_model = context(session, unchecked_panel) |> AgentChatBuilder.build()

      refute Enum.any?(unchecked_model.composer_hints, fn {k, _} ->
               k == "@lib/minga/author.ex"
             end)
    end
  end

  describe "context usage" do
    defp usage(panel_fields) do
      session = fake_session_pid()
      panel = Map.merge(synced_panel([{:assistant, "hi"}]), panel_fields)
      context(session, panel) |> AgentChatBuilder.build() |> Map.fetch!(:context_usage)
    end

    test "shows the total against the window and separates reported from estimated tokens" do
      assert {"62k / 200k context · 31%",
              "58,000 reported by the provider + 4,400 estimated tokens of a 200,000-token window"} =
               usage(%{
                 context_estimate: 62_400,
                 context_reported: 58_000,
                 context_window: 200_000
               })
    end

    test "marks a total with no reported part as estimated" do
      assert {"~1.5k / 8k context · 18%", "1,500 estimated tokens of a 8,000-token window"} =
               usage(%{context_estimate: 1_500, context_reported: nil, context_window: 8_000})
    end

    test "keeps an unknown model limit unknown instead of inventing a window" do
      assert {"~900 context · limit unknown",
              "900 estimated tokens; this model's context limit is unknown"} =
               usage(%{context_estimate: 900, context_reported: nil, context_window: nil})
    end

    test "is absent before the conversation has any context" do
      assert usage(%{context_estimate: 0}) == nil
    end
  end

  test "build/1 carries the composer input focus for transcript scroll gating (#2654)" do
    session = fake_session_pid()
    panel = synced_panel([{:assistant, "hi"}])

    focused = context(session, %{panel | input_focused: true}) |> AgentChatBuilder.build()
    unfocused = context(session, %{panel | input_focused: false}) |> AgentChatBuilder.build()

    assert focused.input_focused
    refute unfocused.input_focused
  end

  test "the question queue note applies only to the queue projection for the exact pending question" do
    session = fake_session_pid()

    target = %MingaAgent.Question.Target{
      session_id: "fixture-agent",
      request_id: "request",
      checkpoint_id: "checkpoint",
      tool_call_id: "question"
    }

    {:ok, question} = MingaAgent.Question.new("Which output?", ["A", "B"])
    agent = AgentState.project_question(%AgentState{}, session, {target, question})
    origin = {"fixture-agent", session, "fixture-agent"}

    row = %MingaAgent.Session.QueuedInputSummary{
      identity: {1, 1},
      kind: :follow_up,
      preview: "Follow-up",
      attachment_count: 0
    }

    for {contents, expected} <- [
          {%{pending: [row], removed: []}, ""},
          {%{
             pending: [row],
             removed: [],
             queued_during_question: %{target | tool_call_id: "old"}
           }, ""},
          {%{pending: [row], removed: [], queued_during_question: target},
           "Queued until you answer Minga's question"}
        ] do
      queue =
        %MingaEditor.Agent.QueueSurface{}
        |> MingaEditor.Agent.QueueSurface.bind(origin)
        |> MingaEditor.Agent.QueueSurface.refresh(origin, contents)

      model =
        context(session, synced_panel([]), agent: agent, queue: queue) |> AgentChatBuilder.build()

      assert model.pending_question.queue_note == expected
    end
  end

  describe "the focused composer's Stop hint" do
    test "shows for every runtime status while the conversation has a turn to stop" do
      session = fake_session_pid()
      panel = %{synced_panel([{:assistant, "hi"}]) | input_focused: true}

      # A turn in plan mode reports :plan, a turn that is starting reports :idle and a turn
      # that reported an error and kept running reports :error. Stop works in all of them.
      for status <- [:thinking, :tool_executing, :plan, :idle, :error] do
        agent =
          %AgentState{}
          |> AgentState.set_status(status)
          |> AgentState.project_stop_target(session, {"session-A", "request-1"})

        model = context(session, panel, agent: agent) |> AgentChatBuilder.build()

        assert {status, stop_hints(model)} == {status, [{"SPC a s", "stop"}]}
      end
    end

    test "GTK uses Linux stop keys rather than the Mac alias" do
      session = fake_session_pid()
      panel = %{synced_panel([]) | input_focused: true}

      agent =
        %AgentState{}
        |> AgentState.set_status(:thinking)
        |> AgentState.project_stop_target(session, {"session-A", "request-1"})

      capabilities = %MingaEditor.Frontend.Capabilities{frontend_type: :native_gui}

      model =
        context(session, panel, agent: agent, backend: :gtk, capabilities: capabilities)
        |> AgentChatBuilder.build()

      assert stop_hints(model) == [{"SPC a s", "stop"}]
    end

    test "Linux GTK4 CUA emits ⌥. in stop_key_hint and composer_hints" do
      session = fake_session_pid()
      panel = %{synced_panel([]) | input_focused: true}
      options = start_supervised!({Options, name: nil})

      agent =
        %AgentState{}
        |> AgentState.set_status(:thinking)
        |> AgentState.project_stop_target(session, {"session-A", "request-1"})

      for space_leader <- [:off, :chord] do
        {:ok, ^space_leader} = Options.set(options, :space_leader, space_leader)

        model =
          context(session, panel,
            agent: agent,
            backend: :gtk,
            capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gtk),
            editing_model: :cua,
            options_server: options
          )
          |> AgentChatBuilder.build()

        assert model.stop_key_hint == "⌥."
        assert stop_hints(model) == [{"⌥.", "stop"}]
        assert hd(model.composer_hints) == {"⌥.", "stop"}
        refute Enum.any?(model.composer_hints, fn {keys, _} -> String.contains?(keys, "⌘") end)
        refute Enum.any?(model.composer_hints, fn {keys, _} -> String.contains?(keys, "SPC") end)
      end
    end

    test "switching between Vim and CUA on Linux GTK4 updates a retained running tool row's stop_key" do
      session = fake_session_pid()
      tc = %{ToolCall.new("tc-run", "shell", %{"command" => "mix test"}) | status: :running}
      panel = synced_panel([{:tool_call, tc}], styled_messages: [nil])

      vim_ctx =
        context(session, panel,
          backend: :gtk,
          capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gtk),
          editing_model: :vim
        )

      {:seed, identity, revision, epoch, _entries} =
        seed = TranscriptUpdate.seed(panel.transcript, 0)

      {:ok, vim_root} = AgentChatBuilder.admit(nil, seed, vim_ctx.intent)
      assert [{id, {:tool_call, %ToolCallView{stop_key: nil}}}] = resident_messages(vim_root)

      cua_intent =
        put_in(vim_ctx.intent, [Access.key!(:frame), Access.key!(:editing_model)], :cua)

      {:ok, cua_root} =
        AgentChatBuilder.admit(vim_root, {:unchanged, identity, revision, epoch}, cua_intent)

      assert [{^id, {:tool_call, %ToolCallView{stop_key: "⌥."}}}] = resident_messages(cua_root)

      {:ok, back_to_vim} =
        AgentChatBuilder.admit(
          cua_root,
          {:unchanged, identity, revision, epoch},
          vim_ctx.intent
        )

      assert [{^id, {:tool_call, %ToolCallView{stop_key: nil}}}] = resident_messages(back_to_vim)
    end

    test "shows while the turn waits for an approval" do
      session = fake_session_pid()
      panel = %{synced_panel([{:assistant, "hi"}]) | input_focused: true}
      target = ApprovalTarget.new("session-A", "request-1", "tool-1")
      args = %{"command" => "mix test"}
      approval = PublicApproval.new(target, "shell", args, Preview.new(:command, "mix test", []))

      agent =
        %AgentState{}
        |> AgentState.set_pending_approval(PendingApproval.new(session, approval))
        |> AgentState.project_stop_target(session, {"session-A", "request-1"})

      assert AgentState.display_status(agent) == :approval_waiting

      model = context(session, panel, agent: agent) |> AgentChatBuilder.build()

      assert stop_hints(model) == [{"SPC a s", "stop"}]
    end

    test "is absent in Visual mode, where no key of the composer stops or sends" do
      session = fake_session_pid()
      panel = %{synced_panel([{:assistant, "hi"}]) | input_focused: true}

      agent =
        %AgentState{}
        |> AgentState.set_status(:thinking)
        |> AgentState.project_stop_target(session, {"session-A", "request-1"})

      ctx = context(session, panel, agent: agent)

      visual = %Minga.Mode.VisualState{visual_anchor: {0, 0}, visual_type: :line}
      editing = MingaEditor.VimState.transition(ctx.workspace.editing, :visual, visual)

      model = AgentChatBuilder.build(put_in(ctx.workspace.editing, editing))

      assert model.composer_hints == [{"esc", "normal"}]
    end

    test "is absent when no turn of this conversation can be stopped" do
      session = fake_session_pid()
      panel = %{synced_panel([{:assistant, "hi"}]) | input_focused: true}
      other = fake_session_pid()

      # The status alone promises nothing: the stop command acts on the stop target.
      for agent <- [
            AgentState.set_status(%AgentState{}, :thinking),
            %AgentState{}
            |> AgentState.set_status(:thinking)
            |> AgentState.project_stop_target(other, {"session-B", "request-9"})
          ] do
        model = context(session, panel, agent: agent) |> AgentChatBuilder.build()

        assert model.composer_hints != []
        assert stop_hints(model) == []
      end
    end
  end

  # The Session announces the Continue offer before the stopped status, and ↩ acts on the offer
  # (`MingaEditor.Commands.Agent.scope_send_or_queue/1`), so the hint names continue, not queue.
  test "the focused composer hints ↩ continue while the stopped status is still on its way" do
    session = fake_session_pid()
    panel = %{synced_panel([{:assistant, "hi"}]) | input_focused: true}

    agent =
      %AgentState{}
      |> AgentState.apply_session_snapshot(session, :thinking, nil, nil, nil)
      |> AgentState.project_continue_target(session, {"session-A", "stopped-request"})

    model = context(session, panel, agent: agent) |> AgentChatBuilder.build()

    assert {"↩", "continue"} in model.composer_hints
    refute {"↩", "queue"} in model.composer_hints
  end

  test "build/1 emits semantic assistant markdown blocks in resident transcript when cache has them" do
    session = fake_session_pid()

    blocks = [
      MarkdownBlock.code_block(123, "elixir", "Elixir", nil, true, [
        [{"IO.puts(:hi)", 0x98BE65, 0x21242B, 0x10}]
      ])
    ]

    panel =
      synced_panel([{:assistant, "```elixir\nIO.puts(:hi)\n```"}],
        styled_messages: [{:markdown_blocks, blocks}]
      )

    model =
      context(session, panel, theme: Theme.Fallback.theme())
      |> AgentChatBuilder.build()

    assert [{1, {:assistant_markdown, ^blocks}} | _] = model.resident_messages
  end

  test "build/1 keeps the full transcript resident for local frontend scrolling (#2654)" do
    session = fake_session_pid()

    panel =
      synced_panel(
        [
          {:assistant, "first"},
          {:assistant, "second"},
          {:assistant, "third"}
        ],
        scroll: Scroll.new(2) |> Scroll.update_metrics(5, 1),
        styled_messages: [nil, nil, nil]
      )

    model =
      context(session, panel)
      |> AgentChatBuilder.build()

    assert [
             {1, :assistant, "first"},
             {2, :assistant, "second"},
             {3, :assistant, "third"}
           ] = Enum.map(model.resident_messages, &message_summary/1)

    # transcript_epoch is a stable, non-nil change token for the session.
    assert is_integer(model.transcript_epoch)
  end

  test "build/1 applies the configured resident byte cap and marks omitted messages" do
    options_server = start_supervised!({Options, name: nil})
    previous_options_server = Process.put(:minga_config_options, options_server)

    on_exit(fn ->
      if is_nil(previous_options_server) do
        Process.delete(:minga_config_options)
      else
        Process.put(:minga_config_options, previous_options_server)
      end
    end)

    session = fake_session_pid()
    panel = synced_panel([{:assistant, "first"}, {:assistant, "second"}, {:assistant, "third"}])
    uncapped = context(session, panel) |> AgentChatBuilder.build()
    retained = Enum.take(uncapped.resident_messages, -2)

    retained_bytes =
      Enum.reduce(retained, 0, fn message, total ->
        total + AgentChatMessageCodec.resident_entry_size(message)
      end)

    assert :ok = Minga.Config.set(:agent_transcript_resident_max_bytes, retained_bytes)

    capped = context(session, panel) |> AgentChatBuilder.build()

    assert capped.resident_messages == retained
    assert capped.resident_truncated?
  end

  test "build/1 sends connect-provider empty state for first-run no-credential sessions" do
    session = fake_session_pid()

    panel =
      synced_panel([{:system, "Session started", :info}],
        empty_state: :credentials_missing
      )

    model =
      context(session, panel)
      |> AgentChatBuilder.build()

    assert [{_, :system, text}] =
             Enum.map(model.resident_messages, &message_summary/1)

    assert text =~ "Connect a provider"
    assert text =~ "/auth anthropic"
    assert text =~ "masked API key prompt"
    assert text =~ "/login"
    refute text =~ "Session started"
  end

  test "build/1 sends pick-model empty state for first-run sessions without a model" do
    session = fake_session_pid()
    panel = synced_panel([{:system, "Session started", :info}], empty_state: :no_model)

    model =
      context(session, panel)
      |> AgentChatBuilder.build()

    assert [{_, :system, text}] =
             Enum.map(model.resident_messages, &message_summary/1)

    assert text =~ "Pick a model"
    assert text =~ "/model"
    assert text =~ "SPC m m"
    refute text =~ "Session started"
  end

  test "build/1 keeps normal first-run display for ready sessions" do
    session = fake_session_pid()
    panel = synced_panel([{:system, "Session started", :info}])

    model =
      context(session, panel)
      |> AgentChatBuilder.build()

    assert [{_, :system, "Session started"}] =
             Enum.map(model.resident_messages, &message_summary/1)
  end

  test "build/1 resolves tool calls with clean summaries and inline diff previews" do
    session = fake_session_pid()

    tool_call =
      ToolCall.new("tc-1", "edit_file", %{
        "path" => "lib/app.ex",
        "expected_revision" => "read-revision",
        "edits" => [%{"old_text" => "old", "new_text" => "new"}]
      })

    panel = synced_panel([{:tool_call, tool_call}], styled_messages: [nil])

    model =
      context(session, panel)
      |> AgentChatBuilder.build()

    assert {1, {:tool_call, view}} = List.first(model.resident_messages)
    assert view.name == "edit_file"
    assert view.summary == "lib/app.ex"
    assert {view.state, view.step} == {:working, "Editing lib/app.ex"}
    assert view.preview_kind == :diff
    assert "file: lib/app.ex" in view.preview_lines
    assert "-old" in view.preview_lines
    assert "+new" in view.preview_lines
  end

  test "build/1 gives completed external edit_file calls a diff preview even with empty result" do
    session = fake_session_pid()

    tool_call =
      ToolCall.new("tc-ext-edit", "edit_file", %{
        "Path" => "lib/protocol.ex",
        "Target" => "old_line",
        "Replacement" => "new_line"
      })
      |> ToolCall.complete("")

    panel = synced_panel([{:tool_call, tool_call}], styled_messages: [nil])

    model =
      context(session, panel)
      |> AgentChatBuilder.build()

    assert {1, {:tool_call, view}} = List.first(model.resident_messages)
    assert view.name == "edit_file"
    assert view.summary == "lib/protocol.ex"
    assert {view.state, view.step} == {:done, "Edited lib/protocol.ex"}
    assert view.result == ""
    assert view.preview_kind == :diff
    assert view.preview_lines == ["file: lib/protocol.ex", "-old_line", "+new_line"]
  end

  test "build/1 omits raw inspected preview lines for completed read-only tool calls" do
    session = fake_session_pid()

    read_only_calls = [
      {"read_file", %{"path" => "lib/app.ex"}, "lib/app.ex"},
      {"grep", %{"pattern" => "defmodule", "path" => "lib"}, "defmodule in lib"},
      {"find", %{"name" => "*.ex", "path" => "lib"}, "*.ex in lib"},
      {"list_directory", %{"path" => "lib"}, "lib"}
    ]

    # A note between the calls keeps each one its own row; adjacent ones would fold into one grouped row.
    panel =
      read_only_calls
      |> Enum.flat_map(fn {name, args, _summary} ->
        [
          {:tool_call, ToolCall.new("tc-#{name}", name, args) |> ToolCall.complete("ok")},
          {:system, "between", :info}
        ]
      end)
      |> synced_panel(styled_messages: List.duplicate(nil, 2 * Enum.count(read_only_calls)))

    model =
      context(session, panel)
      |> AgentChatBuilder.build()

    views = for {_id, {:tool_call, view}} <- model.resident_messages, do: view

    assert Enum.map(views, & &1.summary) ==
             Enum.map(read_only_calls, fn {_name, _args, summary} -> summary end)

    assert Enum.map(views, &{&1.state, &1.step}) == [
             {:done, "Read lib/app.ex"},
             {:done, "Searched for defmodule in lib"},
             {:done, "Found *.ex in lib"},
             {:done, "Listed lib"}
           ]

    assert Enum.all?(views, &(&1.preview_lines == []))
  end

  test "build/1 summarizes fetch_url by destination, error, and truncation with redacted preview details" do
    session = fake_session_pid()

    doom_url =
      "https://raw.githubusercontent.com/doomemacs/doomemacs/master/docs/keybindings.org"

    doom_label = "raw.githubusercontent.com/doomemacs/doomemacs/master/docs/keybindings.org"
    secret_url = "https://user:secret@docs.example.com/guide?token=abc#top"
    secret_redacted = "https://docs.example.com/guide"

    {:ok, full_range} = Range.new(:full, :bytes, 0, 7, 7)
    {:ok, full_output} = Output.new("# Guide", :complete, full_range)
    {:ok, truncated_range} = Range.new(:requested, :bytes, 0, 1000, :unknown)

    {:ok, truncated_output} =
      Output.new(
        "[Response truncated at max_bytes. The text below is a prefix.]\n\nhello",
        :complete,
        truncated_range
      )

    running = ToolCall.new("f-run", "fetch_url", %{"url" => doom_url, "max_bytes" => 1000})

    succeeded =
      ToolCall.new("f-ok", "fetch_url", %{"url" => secret_url, "max_bytes" => 51_200})
      |> ToolCall.complete("# Guide", full_output)

    not_found =
      ToolCall.new("f-404", "fetch_url", %{"url" => doom_url, "max_bytes" => 1000})
      |> ToolCall.error("fetch failed with HTTP 404: not found")

    timed_out =
      ToolCall.new("f-to", "fetch_url", %{"url" => secret_url, "max_bytes" => 1000})
      |> ToolCall.error("failed to fetch #{secret_redacted}: request timed out after 10000ms")

    truncated =
      ToolCall.new("f-trunc", "fetch_url", %{"url" => secret_url, "max_bytes" => 1000})
      |> ToolCall.complete(truncated_output.view, truncated_output)

    stale_restored =
      ToolCall.restore(
        id: "f-stale",
        name: "fetch_url",
        args: %{"url" => doom_url, "max_bytes" => 1000},
        preview: Preview.new(:args, "%{max_bytes: 1000}", ["%{max_bytes: 1000}"]),
        status: :error,
        is_error: true,
        collapsed: false,
        result: "fetch failed with HTTP 404: not found",
        failure_summary: nil
      )

    calls = [running, succeeded, not_found, timed_out, truncated, stale_restored]

    panel =
      calls
      |> Enum.map(&{:tool_call, &1})
      |> synced_panel(styled_messages: List.duplicate(nil, length(calls)))

    model = context(session, panel) |> AgentChatBuilder.build()
    views = for {_id, {:tool_call, view}} <- model.resident_messages, do: view

    assert Enum.map(views, &{&1.state, &1.step, &1.collapsed}) == [
             {:working, "Fetching #{doom_label}", true},
             {:done, "Fetched docs.example.com/guide", true},
             {:failed, "Couldn’t fetch #{doom_label} · 404 Not Found", false},
             {:failed, "Couldn’t fetch docs.example.com/guide · Timed out", false},
             {:done, "Fetched docs.example.com/guide · Truncated at 1,000 bytes", true},
             {:failed, "Couldn’t fetch #{doom_label} · 404 Not Found", false}
           ]

    for view <- views do
      refute view.step =~ "max_bytes"
      refute view.step =~ "secret"
      refute view.step =~ "token="
    end

    assert Enum.at(views, 1).preview_lines == [
             "URL: #{secret_redacted}",
             "Output limit: 51,200 bytes"
           ]

    assert Enum.at(views, 2).preview_lines == [
             "URL: #{doom_url}",
             "Output limit: 1,000 bytes"
           ]

    assert Enum.at(views, 3).preview_lines == [
             "URL: #{secret_redacted}",
             "Output limit: 1,000 bytes"
           ]

    assert Enum.at(views, 4).preview_lines == [
             "URL: #{secret_redacted}",
             "Output limit: 1,000 bytes"
           ]

    assert Enum.at(views, 5).preview_lines == [
             "URL: #{doom_url}",
             "Output limit: 1,000 bytes"
           ]

    activity =
      MingaEditor.Agent.Activity.new()
      |> MingaEditor.Agent.Activity.start_tool("f-run", "fetch_url", %{
        "url" => doom_url,
        "max_bytes" => 1000
      })

    assert activity.active_action == Enum.at(views, 0).step

    # Malformed userinfo, scheme-less userinfo, and secret-shaped path tokens stay redacted everywhere.
    redaction_cases = [
      {"f-malformed", "https://user:secret@", ["user:secret"]},
      {"f-schemeless", "user:secret@example.com/path?token=abc", ["user:secret", "token="]},
      {"f-token-path", "https://example.com/ghp_1234567890abcdef", ["ghp_1234567890abcdef"]}
    ]

    redaction_calls =
      Enum.map(redaction_cases, fn {id, url, _secrets} ->
        {:tool_call, ToolCall.new(id, "fetch_url", %{"url" => url, "max_bytes" => 1000})}
      end)

    redaction_model =
      redaction_calls
      |> synced_panel(styled_messages: List.duplicate(nil, length(redaction_calls)))
      |> then(&context(session, &1))
      |> AgentChatBuilder.build()

    redaction_views = for {_id, {:tool_call, view}} <- redaction_model.resident_messages, do: view

    for {{id, url, secrets}, view} <- Enum.zip(redaction_cases, redaction_views) do
      active =
        MingaEditor.Agent.Activity.new()
        |> MingaEditor.Agent.Activity.start_tool(id, "fetch_url", %{
          "url" => url,
          "max_bytes" => 1000
        })

      for secret <- secrets do
        refute view.summary =~ secret
        refute view.step =~ secret
        refute active.active_action =~ secret
        assert Enum.all?(view.preview_lines, &(not String.contains?(&1, secret)))
      end
    end

    # Cancelled-before-execution and approval headlines redact before clipping as well.
    token_url = "https://example.com/ghp_1234567890abcdef"

    long_token_url =
      "https://example.com/" <> String.duplicate("a", 215) <> "ghp_1234567890abcdef"

    cancelled_before =
      ToolCall.restore(
        id: "f-cancel-before",
        name: "fetch_url",
        args: %{"url" => token_url, "max_bytes" => 1000},
        status: :cancelled,
        terminal_reason: :before_execution,
        is_error: true,
        collapsed: true,
        result: "cancelled"
      )

    long_cancelled_before =
      ToolCall.restore(
        id: "f-long-cancel-before",
        name: "fetch_url",
        args: %{"url" => long_token_url, "max_bytes" => 1000},
        status: :cancelled,
        terminal_reason: :before_execution,
        is_error: true,
        collapsed: true,
        result: "cancelled"
      )

    cancel_model =
      [{:tool_call, cancelled_before}, {:tool_call, long_cancelled_before}]
      |> synced_panel(styled_messages: [nil, nil])
      |> then(&context(session, &1))
      |> AgentChatBuilder.build()

    cancel_views = for {_id, {:tool_call, view}} <- cancel_model.resident_messages, do: view

    for view <- cancel_views do
      refute view.summary =~ "ghp_"
      refute view.step =~ "ghp_"
      assert view.step =~ "[REDACTED]"
    end

    target = ApprovalTarget.new("session-fetch-redact", "req-fetch-redact", "f-approval-redact")
    approval_args = %{"url" => token_url, "max_bytes" => 1000}

    approval =
      PublicApproval.new(
        target,
        "fetch_url",
        approval_args,
        ToolApproval.build_preview("fetch_url", approval_args)
      )

    pending = PendingApproval.new(session, approval)
    agent = AgentState.set_pending_approval(%AgentState{}, pending)

    approval_panel =
      synced_panel(
        [{:tool_call, ToolCall.new(target.tool_call_id, "fetch_url", approval_args)}],
        styled_messages: [nil]
      )

    assert [{_id, {:approval_tool_call, %ApprovalView{summary: headline}}}] =
             context(session, approval_panel, agent: agent)
             |> AgentChatBuilder.build()
             |> Map.fetch!(:resident_messages)

    assert headline == "Fetch example.com/[REDACTED]?"
    refute headline =~ "ghp_1234567890abcdef"
  end

  test "a run of finished reads and searches shows as one row that counts them and lists each call" do
    session = fake_session_pid()

    calls = [
      ToolCall.new("tc-a", "read_file", %{"path" => "lib/a.ex"}) |> ToolCall.complete("ok"),
      ToolCall.new("tc-b", "read_file", %{"path" => "lib/b.ex"}) |> ToolCall.complete("ok"),
      ToolCall.new("tc-c", "grep", %{"pattern" => "retry", "path" => "lib"})
      |> ToolCall.complete("ok"),
      ToolCall.new("tc-d", "shell", %{"command" => "mix test"}) |> ToolCall.complete("ok"),
      ToolCall.new("tc-e", "read_file", %{"path" => "lib/e.ex"}) |> ToolCall.complete("ok")
    ]

    panel =
      calls
      |> Enum.map(&{:tool_call, &1})
      |> synced_panel(styled_messages: List.duplicate(nil, Enum.count(calls)))

    model = context(session, panel) |> AgentChatBuilder.build()
    views = for {_id, {:tool_call, view}} <- model.resident_messages, do: view

    assert Enum.map(views, &{&1.state, &1.step}) == [
             {:done, "Read 2 files and searched for 1 pattern"},
             {:done, "Ran `mix test`"},
             {:done, "Read lib/e.ex"}
           ]

    [group | _] = views
    assert group.result == "Read lib/a.ex\nRead lib/b.ex\nSearched for retry in lib"
    assert group.collapsed
    assert group.preview_lines == []
  end

  test "build/1 uses captured write_file previews instead of recomputing current disk state" do
    session = fake_session_pid()
    path = "/tmp/minga-agent-chat-write-preview.txt"

    tool_call =
      ToolCall.new("tc-write", "write_file", %{"path" => path, "content" => "new\n"})
      |> ToolCall.set_preview(ToolApproval.build_file_diff_preview(path, "old\n", "new\n"))
      |> ToolCall.complete("wrote file")

    panel = synced_panel([{:tool_call, tool_call}], styled_messages: [nil])

    model =
      context(session, panel)
      |> AgentChatBuilder.build()

    assert {1, {:tool_call, view}} = List.first(model.resident_messages)
    assert view.name == "write_file"
    assert view.summary == path
    assert view.preview_kind == :diff
    assert "file: #{path}" in view.preview_lines
    assert "-old" in view.preview_lines
    assert "+new" in view.preview_lines
  end

  test "build/1 does not invent write_file transcript previews from current disk state" do
    session = fake_session_pid()
    path = "/tmp/minga-agent-chat-write-preview.txt"

    tool_call =
      ToolCall.new("tc-write", "write_file", %{"path" => path, "content" => "new\n"})
      |> ToolCall.complete("wrote file")

    panel = synced_panel([{:tool_call, tool_call}], styled_messages: [nil])

    model =
      context(session, panel)
      |> AgentChatBuilder.build()

    assert {1, {:tool_call, view}} = List.first(model.resident_messages)
    assert view.name == "write_file"
    assert view.summary == path
    assert view.preview_kind == :target
    assert view.preview_lines == []
  end

  test "build/1 projects a source-bound public approval without replacing its captured preview" do
    session = fake_session_pid()
    target = ApprovalTarget.new("session/会", "admitted-request/é", "tc/🛠")
    args = %{"path" => "lib/app.ex", "old_text" => "old", "new_text" => "new"}
    preview = Preview.new(:diff, "captured lib/app.ex", ["-captured old", "+captured new"])
    approval = PublicApproval.new(target, "edit_file", args, preview)
    pending = PendingApproval.new(session, approval)
    agent = AgentState.set_pending_approval(%AgentState{}, pending)
    tool_call = ToolCall.new(target.tool_call_id, approval.name, args)
    other = ToolCall.new("unrelated", "read_file", %{"path" => "README.md"})
    theme = Theme.Fallback.theme()

    for styled_messages <- [nil, [{:styled_lines, [[{"cached output", 0xBBC2CF, 0, 0}]]}]] do
      panel =
        synced_panel([{:tool_call, tool_call}, {:tool_call, other}],
          styled_messages: styled_messages
        )

      model = context(session, panel, agent: agent, theme: theme) |> AgentChatBuilder.build()

      assert [
               {1,
                {:approval_tool_call,
                 %ApprovalView{
                   name: "edit_file",
                   session_id: "session/会",
                   request_id: "admitted-request/é",
                   tool_call_id: "tc/🛠",
                   summary: "Edit lib/app.ex?",
                   preview_kind: :diff,
                   preview_lines: ["-captured old", "+captured new"]
                 }}},
               {2, {:tool_call, %ToolCallView{name: "read_file", summary: "README.md"}}}
               | _
             ] = model.resident_messages
    end
  end

  test "a tool blocked by a missing folder shows the refusal in the collapsed transcript without offering New agent in folder…" do
    line = "This conversation has no working folder."
    step = "File listing stopped. " <> line
    session = fake_session_pid()

    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(session, "fixture-agent", nil, make_ref()),
      provider_phase: :running,
      credential_readiness: :configured,
      operation: :idle,
      model_selection: nil,
      problem: nil
    }

    declined =
      "no-folder-call"
      |> ToolCall.new("list_directory", %{"path" => "."})
      |> ToolCall.refuse_without_folder(line)

    ordinary = %{declined | id: "user-denied", terminal_reason: nil}
    panel = synced_panel([{:tool_call, declined}, {:tool_call, ordinary}])

    model =
      context(session, panel, connection: connection, theme: Theme.Fallback.theme())
      |> AgentChatBuilder.build()

    assert [
             {1,
              {:tool_call,
               %ToolCallView{
                 status: :denied,
                 state: :stopped,
                 collapsed: true,
                 step: ^step,
                 folder_recovery: nil,
                 result: ^line
               } = card}},
             {2, {:tool_call, %ToolCallView{folder_recovery: nil, step: "You denied listing ."}}}
             | _
           ] = model.resident_messages

    assert <<0x04, _rest::binary>> =
             AgentChatMessageCodec.encode_message_body({:tool_call, card})
  end

  test "a prompt declined by a read-only conversation is a calm row, never an error row" do
    # Both frontends draw the row from this model and decode the same level byte: 0 is the calm one, 1 the red one.
    declined =
      "Your draft was not sent and is preserved. This conversation can only be read here. " <>
        "Start a new conversation, or restore it in ~/code/api."

    panel = synced_panel([{:system, declined, :info}])

    model =
      context(fake_session_pid(), panel, theme: Theme.Fallback.theme())
      |> AgentChatBuilder.build()

    assert [{1, {:system, ^declined, :info} = row} | _] = model.resident_messages
    assert <<0x05, 0, _rest::binary>> = AgentChatMessageCodec.encode_message_body(row)

    # Nothing failed: the row alone does not put the conversation in the failed or needs-you state.
    # The session test asserts that its status is what it was before the prompt.
    refute model.status in [:error, :needs_you]
  end

  test "an approval card's headline asks in the decision's words and never names the raw tool" do
    session = fake_session_pid()

    for {name, args, headline} <- [
          {"write_file", %{"path" => "./notes.txt", "content" => "hello"}, "Write ./notes.txt?"},
          {"shell", %{"command" => "mix ecto.reset"}, "Run `mix ecto.reset`?"},
          {"edit_file", %{"path" => "lib/a.ex"}, "Edit lib/a.ex?"},
          {"multi_edit_file", %{"path" => "lib/a.ex"}, "Edit lib/a.ex?"},
          {"apply_diff", %{"path" => "lib/a.ex"}, "Apply a diff to lib/a.ex?"},
          {"lsp_rename", %{}, "Run lsp rename?"}
        ] do
      target = ApprovalTarget.new("session-A", "request-1", "tool-1")
      approval = PublicApproval.new(target, name, args, Preview.new(:args, "raw", []))

      agent =
        AgentState.set_pending_approval(%AgentState{}, PendingApproval.new(session, approval))

      panel = synced_panel([{:tool_call, ToolCall.new(target.tool_call_id, name, args)}])

      model = context(session, panel, agent: agent) |> AgentChatBuilder.build()

      assert [{_id, {:approval_tool_call, %ApprovalView{summary: ^headline}}} | _] =
               model.resident_messages

      refute headline =~ name
    end
  end

  test "a queued tool shows a waiting step until the worker starts its clock" do
    session = fake_session_pid()
    tool = ToolCall.waiting("tool-1", "shell", %{"command" => "mix test"}, nil)
    started = ToolCall.begin_execution(tool, -10, 100)

    waiting_chat =
      context(session, synced_panel([{:tool_call, tool}])) |> AgentChatBuilder.build()

    assert [
             {id,
              {:tool_call,
               %ToolCallView{
                 state: :waiting,
                 step: "Waiting to run `mix test`",
                 started_at_unix_ms: nil,
                 stop_key: nil
               } = waiting}}
             | _
           ] = waiting_chat.resident_messages

    assert {^id, _body, nil} = AgentChatMessageCodec.resident_entry({id, {:tool_call, waiting}})

    running_chat =
      context(session, synced_panel([{:tool_call, started}])) |> AgentChatBuilder.build()

    assert [
             {^id,
              {:tool_call,
               %ToolCallView{
                 state: :working,
                 step: "Running `mix test`",
                 started_at_unix_ms: 100
               }}}
             | _
           ] = running_chat.resident_messages
  end

  test "running tool stop_key and composer hints emit ⌘ only on :macos, never on :gtk4" do
    session = fake_session_pid()

    tool =
      ToolCall.begin_execution(
        ToolCall.waiting("tool-1", "shell", %{"command" => "mix test"}, nil),
        -10,
        100
      )

    panel = %{synced_panel([{:tool_call, tool}]) | input_focused: true}

    agent =
      %AgentState{}
      |> AgentState.project_stop_target(session, {"session-A", "request-1"})

    macos_chat =
      context(session, panel,
        agent: agent,
        backend: :gui,
        capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gui)
      )
      |> AgentChatBuilder.build()

    assert [{_id, {:tool_call, %ToolCallView{stop_key: "⌘."}}}] = macos_chat.resident_messages
    assert {"⌘.", "stop"} in macos_chat.composer_hints

    gtk_chat =
      context(session, panel,
        agent: agent,
        backend: :gtk,
        capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gtk)
      )
      |> AgentChatBuilder.build()

    assert [{_id, {:tool_call, %ToolCallView{stop_key: nil}}}] = gtk_chat.resident_messages

    assert Enum.all?(gtk_chat.composer_hints, fn {keys, _action} ->
             not String.contains?(keys, "⌘")
           end)
  end

  test "running tool stop_key and composer hints emit ⌥. on :gtk4 in CUA mode" do
    session = fake_session_pid()

    tool =
      ToolCall.begin_execution(
        ToolCall.waiting("tool-1", "shell", %{"command" => "mix test"}, nil),
        -10,
        100
      )

    panel = %{synced_panel([{:tool_call, tool}]) | input_focused: true}

    agent =
      %AgentState{}
      |> AgentState.project_stop_target(session, {"session-A", "request-1"})

    gtk_cua_chat =
      context(session, panel,
        agent: agent,
        backend: :gtk,
        capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gtk),
        editing_model: :cua
      )
      |> AgentChatBuilder.build()

    assert [{_id, {:tool_call, %ToolCallView{stop_key: "⌥."}}}] = gtk_cua_chat.resident_messages
    assert gtk_cua_chat.stop_key_hint == "⌥."
    assert {"⌥.", "stop"} in gtk_cua_chat.composer_hints
  end

  test "build/1 does not reactivate historical tool cards when a request reuses a tool ID" do
    session = fake_session_pid()
    target = ApprovalTarget.new("session-A", "new-admitted-request", "reused-tool-id")
    args = %{"command" => "echo current"}
    preview = Preview.new(:command, "echo current", ["echo current"])
    approval = PublicApproval.new(target, "shell", args, preview)

    agent =
      AgentState.set_pending_approval(%AgentState{}, PendingApproval.new(session, approval))

    completed =
      ToolCall.new(target.tool_call_id, "shell", %{"command" => "echo old"})
      |> ToolCall.complete("old output")

    rejected =
      ToolCall.new(target.tool_call_id, "shell", %{"command" => "echo denied"})
      |> ToolCall.error("denied")

    abandoned = ToolCall.new(target.tool_call_id, "shell", %{"command" => "echo abandoned"})

    current = ToolCall.new(target.tool_call_id, "shell", args)
    theme = Theme.Fallback.theme()

    panel =
      synced_panel([
        {:tool_call, abandoned},
        {:tool_call, completed},
        {:tool_call, rejected},
        {:tool_call, current}
      ])

    model = context(session, panel, agent: agent, theme: theme) |> AgentChatBuilder.build()

    assert [
             {1, {:tool_call, %ToolCallView{status: :running}}},
             {2, {:tool_call, %ToolCallView{status: :complete, result: "old output"}}},
             {3, {:tool_call, %ToolCallView{status: :error, result: "denied", is_error: true}}},
             {4,
              {:approval_tool_call,
               %ApprovalView{
                 session_id: "session-A",
                 request_id: "new-admitted-request",
                 tool_call_id: "reused-tool-id",
                 summary: "Run `echo current`?"
               }}}
             | _
           ] = model.resident_messages
  end

  test "a retained output offer survives unrelated streaming but not a conversation change" do
    session = fake_session_pid()

    connection = fn epoch ->
      %ConnectionSnapshot{
        target: ConnectionTarget.new(session, "retained-offer", nil, epoch),
        credential_readiness: :checking,
        model_selection: nil,
        provider_phase: :stopped,
        operation: :idle,
        problem: nil
      }
    end

    {:ok, token} = Reference.token("retained-offer", String.duplicate("a", 32))

    {:ok, reference} =
      Reference.new(
        token: token,
        media_type: "text/plain",
        bytes: 7,
        sha256: Reference.digest("content")
      )

    {:ok, range} = Range.new(:full, :bytes, 0, 7, 7)
    {:ok, output} = Output.new("", :complete, range, reference: reference)
    tool = ToolCall.new("retained", "shell", %{}) |> ToolCall.complete("", output)
    preview_only = ToolCall.new("preview", "shell", %{}) |> ToolCall.complete("preview")
    messages = [{:tool_call, tool}, {:tool_call, preview_only}]
    connection = connection.(make_ref())
    source = SourceTranscript.new(messages, ~U[2026-01-01 00:00:00Z], make_ref())
    {:snapshot, snapshot} = SourceTranscript.since(source, :snapshot)
    style = {nil, %{}, fn _message, _id, _syntax -> nil end}

    projection =
      TranscriptProjection.replace(
        TranscriptProjection.new(),
        snapshot.entries,
        snapshot.pinned_ids,
        snapshot.cursor,
        style
      )

    panel = Panel.install_transcript(Panel.new(), projection, :keep)

    assert [
             {1, {:tool_call, %ToolCallView{retained_output_offer: <<_::128>> = offer} = card}},
             {2, {:tool_call, %ToolCallView{retained_output_offer: nil}}}
             | _
           ] =
             context(session, panel, connection: connection)
             |> AgentChatBuilder.build()
             |> Map.fetch!(:resident_messages)

    assert <<0x0B, ^offer::binary-size(16), _::binary>> =
             AgentChatMessageCodec.encode_message_body({:tool_call, card})

    source = SourceTranscript.append(source, {:assistant, "Streaming"})
    assert {:changes, changes} = SourceTranscript.since(source, snapshot.cursor)

    {streaming_projection, :follow} =
      TranscriptProjection.apply_changes(projection, changes, :follow, style)

    streaming =
      context(session, Panel.install_transcript(panel, streaming_projection, :keep),
        connection: connection
      )
      |> AgentChatBuilder.build()

    assert [{1, {:tool_call, %ToolCallView{retained_output_offer: ^offer}}} | _] =
             streaming.resident_messages

    replacement = SourceTranscript.new(messages, ~U[2026-01-01 00:00:00Z], make_ref())
    {:snapshot, snapshot} = SourceTranscript.since(replacement, :snapshot)

    changed_projection =
      TranscriptProjection.replace(
        streaming_projection,
        snapshot.entries,
        snapshot.pinned_ids,
        snapshot.cursor,
        style
      )

    changed =
      context(session, Panel.install_transcript(panel, changed_projection, :keep),
        connection: connection
      )
      |> AgentChatBuilder.build()

    assert [
             {1, {:tool_call, %ToolCallView{retained_output_offer: <<_::128>> = changed_offer}}}
             | _
           ] =
             changed.resident_messages

    refute changed_offer == offer
  end

  test "background_job notices render compact outcomes with full commands in details and distinct output offers" do
    session = fake_session_pid()

    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(session, "bg-jobs", nil, make_ref()),
      credential_readiness: :checking,
      model_selection: nil,
      provider_phase: :stopped,
      operation: :idle,
      problem: nil
    }

    now = ~U[2026-11-24 12:00:00Z]
    {:ok, token_a} = Reference.token("bg-jobs", String.duplicate("a", 32))
    {:ok, token_b} = Reference.token("bg-jobs", String.duplicate("b", 32))

    {:ok, ref_a} =
      Reference.new(
        token: token_a,
        media_type: "text/plain",
        bytes: 10,
        sha256: Reference.digest("passed out")
      )

    {:ok, ref_b} =
      Reference.new(
        token: token_b,
        media_type: "text/plain",
        bytes: 10,
        sha256: Reference.digest("failed out")
      )

    passed =
      MingaAgent.Session.JobLedger.Record.admit(
        "job-1",
        1,
        %{
          command: "mix test test/a_test.exs --trace",
          cwd: "/tmp",
          background?: true,
          timeout_secs: 30
        },
        now
      )
      |> MingaAgent.Session.JobLedger.Record.settle(
        :completed,
        0,
        %{reference: ref_a, preview: "passed out"},
        now
      )
      |> MingaAgent.Session.JobNotice.tool_call()

    failed =
      MingaAgent.Session.JobLedger.Record.admit(
        "job-2",
        1,
        %{
          command: "mix test test/b_test.exs --trace",
          cwd: "/tmp",
          background?: true,
          timeout_secs: 30
        },
        now
      )
      |> MingaAgent.Session.JobLedger.Record.settle(
        :failed,
        1,
        %{reference: ref_b, preview: "failed out"},
        now
      )
      |> MingaAgent.Session.JobNotice.tool_call()

    unavailable =
      MingaAgent.Session.JobLedger.Record.admit(
        "job-3",
        1,
        %{command: "cargo build --release", cwd: "/tmp", background?: true, timeout_secs: 30},
        now
      )
      |> MingaAgent.Session.JobLedger.Record.interrupt(:restart, now)
      |> MingaAgent.Session.JobNotice.tool_call()

    messages = [{:tool_call, passed}, {:tool_call, failed}, {:tool_call, unavailable}]
    source = SourceTranscript.new(messages, now, make_ref())
    {:snapshot, snapshot} = SourceTranscript.since(source, :snapshot)
    style = {nil, %{}, fn _message, _id, _syntax -> nil end}

    projection =
      TranscriptProjection.replace(
        TranscriptProjection.new(),
        snapshot.entries,
        snapshot.pinned_ids,
        snapshot.cursor,
        style
      )

    panel = Panel.install_transcript(Panel.new(), projection, :keep)

    assert [
             {1, {:tool_call, %ToolCallView{} = passed_view}},
             {2, {:tool_call, %ToolCallView{} = failed_view}},
             {3, {:tool_call, %ToolCallView{} = unavailable_view}}
           ] =
             context(session, panel, connection: connection)
             |> AgentChatBuilder.build()
             |> Map.fetch!(:resident_messages)

    assert passed_view.step == "Tests passed"
    assert passed_view.summary == ""
    assert passed_view.collapsed == true
    assert passed_view.preview_lines == ["$ mix test test/a_test.exs --trace"]
    assert <<_::128>> = offer_a = passed_view.retained_output_offer

    assert failed_view.step == "Tests failed · exit 1"
    assert failed_view.summary == ""
    assert failed_view.collapsed == false
    assert failed_view.state == :failed
    assert failed_view.preview_lines == ["$ mix test test/b_test.exs --trace"]
    assert <<_::128>> = offer_b = failed_view.retained_output_offer
    refute offer_a == offer_b

    assert unavailable_view.step == "Build interrupted · output unavailable"
    assert unavailable_view.retained_output_offer == nil
    assert unavailable_view.result == "Output unavailable."
  end

  describe "the approval card's keys" do
    setup do
      session = fake_session_pid()
      target = ApprovalTarget.new("session-A", "admitted-request", "tc-shell")
      args = %{"command" => "echo hello"}
      approval = PublicApproval.new(target, "shell", args, Preview.new(:command, "echo", []))

      agent =
        AgentState.set_pending_approval(%AgentState{}, PendingApproval.new(session, approval))

      panel = synced_panel([{:tool_call, ToolCall.new(target.tool_call_id, "shell", args)}])
      %{session: session, agent: agent, panel: panel}
    end

    test "answer the card while the composer is unfocused, and say how to leave it while it has focus",
         %{session: session, agent: agent, panel: panel} do
      unfocused =
        context(session, %{panel | input_focused: false}, agent: agent)
        |> AgentChatBuilder.build()

      assert [{_, {:approval_tool_call, %ApprovalView{key_hint: nil, actions: [_ | _]}}} | _] =
               unfocused.resident_messages

      focused = context(session, %{panel | input_focused: true}, agent: agent)

      for {editing_model, mode, keys} <- [
            {:vim, :insert, "esc esc"},
            {:vim, :visual, "esc esc"},
            {:vim, :normal, "esc"},
            {:cua, :insert, "esc"}
          ] do
        intent =
          focused.intent
          |> put_in([Access.key!(:frame), Access.key!(:editing_model)], editing_model)
          |> put_in([Access.key!(:workspace), Access.key!(:editing), Access.key!(:mode)], mode)

        assert [{_, {:approval_tool_call, %ApprovalView{key_hint: hint}}} | _] =
                 seeded_messages(intent, panel.transcript)

        assert hint == {keys, "answer with keys"}, "#{editing_model} #{mode}"
      end
    end

    test "a completion popup or an overlay above the composer takes an esc of its own first",
         %{session: session, agent: agent, panel: panel} do
      popup =
        MingaEditor.Agent.MentionCompletion.new(
          ["lib/a.ex"],
          %MingaEditor.Agent.MentionRanking.Signals{open: ["lib/a.ex"]},
          0,
          0
        )

      focused = context(session, %{panel | input_focused: true}, agent: agent)
      picker = %{focused.intent.frame.focus_owner | responder: :picker_query, surface: :picker}
      command = %{focused.intent.frame.focus_owner | surface: :command_completion}

      for {editing_model, mode, popup, owner, keys} <- [
            {:vim, :insert, popup, nil, "esc esc esc"},
            {:vim, :normal, popup, nil, "esc esc"},
            {:cua, :insert, popup, nil, "esc esc"},
            {:vim, :insert, nil, picker, "esc esc esc"},
            {:vim, :insert, popup, picker, "esc esc esc esc"},
            {:cua, :insert, nil, picker, "esc esc"},
            # `:` command completion comes with :command mode, which already counts its esc.
            {:vim, :command, nil, command, "esc esc"}
          ] do
        intent =
          focused.intent
          |> put_in([Access.key!(:frame), Access.key!(:editing_model)], editing_model)
          |> put_in([Access.key!(:workspace), Access.key!(:editing), Access.key!(:mode)], mode)
          |> put_in(
            [Access.key!(:workspace), Access.key!(:agent_ui), Access.key!(:panel)],
            %{intent_panel(focused.intent) | mention_completion: popup}
          )
          |> then(fn intent ->
            if owner, do: put_in(intent.frame.focus_owner, owner), else: intent
          end)

        assert [{_, {:approval_tool_call, %ApprovalView{key_hint: {^keys, _action}}}} | _] =
                 seeded_messages(intent, panel.transcript),
               "#{editing_model} #{mode} popup=#{popup != nil} overlay=#{owner != nil}"
      end
    end

    test "moving focus re-derives the card without a transcript change",
         %{session: session, agent: agent, panel: panel} do
      ctx = context(session, %{panel | input_focused: true}, agent: agent)

      {:seed, identity, revision, epoch, _entries} =
        seed = TranscriptUpdate.seed(panel.transcript, 0)

      {:ok, focused} = AgentChatBuilder.admit(nil, seed, ctx.intent)

      unfocused_intent =
        update_in(
          ctx.intent,
          [Access.key!(:workspace), Access.key!(:agent_ui), Access.key!(:panel)],
          &%{&1 | input_focused: false}
        )

      {:ok, unfocused} =
        AgentChatBuilder.admit(
          focused,
          {:unchanged, identity, revision, epoch},
          unfocused_intent
        )

      assert [{id, {:approval_tool_call, %ApprovalView{key_hint: {_keys, _action}}}} | _] =
               resident_messages(focused)

      assert [{^id, {:approval_tool_call, %ApprovalView{key_hint: nil}}} | _] =
               resident_messages(unfocused)
    end
  end

  test "build/1 removes resolved controls without changing the tool card's stable message ID" do
    session = fake_session_pid()
    target = ApprovalTarget.new("session-A", "admitted-request", "tc-shell")
    args = %{"command" => "echo hello"}
    preview = Preview.new(:command, "echo hello", ["echo hello"])
    approval = PublicApproval.new(target, "shell", args, preview)

    agent =
      AgentState.set_pending_approval(%AgentState{}, PendingApproval.new(session, approval))

    tool_call = ToolCall.new(target.tool_call_id, "shell", args) |> ToolCall.set_preview(preview)
    message = {:tool_call, tool_call}
    panel = synced_panel([message], message_ids: [{42, message}])
    pending = context(session, panel, agent: agent) |> AgentChatBuilder.build()

    assert [
             {42, {:approval_tool_call, %ApprovalView{}}}
             | _
           ] =
             pending.resident_messages

    failure = StartFailure.timed_out(StartRequest.default())

    for {phase, presented} <- [
          {:starting, :starting},
          {{:failed, failure}, {:failed, failure.message, @retry_remedy}},
          {:unavailable, :unavailable}
        ] do
      model =
        context(session, panel, agent: agent, lifecycle: phase, draft: "Unsent draft café")
        |> AgentChatBuilder.build()

      assert model.visible?
      assert model.lifecycle == presented
      assert model.prompt == "Unsent draft café"

      refute Enum.any?(
               model.resident_messages,
               &(match?({_, {:approval_tool_call, _}}, &1) or
                   match?({_, {:approval_tool_call, _}, _}, &1))
             )
    end

    resolved_agent = AgentState.clear_approval(agent, target, session)

    for resolved_tool <- [
          tool_call,
          ToolCall.complete(tool_call, "hello"),
          ToolCall.error(tool_call, "denied")
        ] do
      message = {:tool_call, resolved_tool}
      panel = synced_panel([message], message_ids: [{42, message}])
      model = context(session, panel, agent: resolved_agent) |> AgentChatBuilder.build()

      assert [{42, {:tool_call, %ToolCallView{} = view}} | _] = model.resident_messages
      assert view.status == resolved_tool.status
      assert view.result == resolved_tool.result
      assert view.is_error == resolved_tool.is_error
      assert view.preview_kind == :command
      assert view.preview_lines == ["echo hello"]

      refute Enum.any?(
               model.resident_messages,
               &(match?({_, {:approval_tool_call, _}}, &1) or
                   match?({_, {:approval_tool_call, _}, _}, &1))
             )
    end
  end

  describe "streamed transcript transfer" do
    test "equal IDs in two editors retain their own coherent dashboard and transcript revisions" do
      {:ok, left} = Publication.host(start_supervised!({Publication, name: nil}))

      {:ok, right} =
        Publication.host(
          start_supervised!(Supervisor.child_spec({Publication, name: nil}, id: :right_editor))
        )

      source = {:bundle, :test_footer}

      declarations = fn status ->
        [
          %{id: "status", surface: :transcript_enrichment, payload: {:system, status, :warning}},
          %{id: "status", surface: :dashboard_section, payload: [%Text{text: status}]},
          %{
            id: "earlier",
            surface: :transcript_enrichment,
            target: :agent_chat,
            priority: 20,
            payload: {:system, "Before the status", :info}
          }
        ]
      end

      :ok = SemanticUIRegistry.register_many(left, source, declarations.("Original"))
      :ok = SemanticUIRegistry.register_many(right, source, declarations.("Independent"))

      session = fake_session_pid()
      panel = synced_panel([{:user, "Hello"}])
      capture = fn host -> context(session, panel, panel_publication: host).intent end
      captured = capture.(left)

      [note, dashboard, early] = declarations.("Invalid")

      assert {:error, {:invalid, :target}} =
               SemanticUIRegistry.register_many(left, source, [
                 dashboard,
                 Map.put(note, :target, :subagent_peek),
                 early
               ])

      live = fn intent ->
        [%{card_id: card_id, panel: %{content: [%Text{text: card_text}]}}] =
          intent.frame.extension_panels

        assert [
                 {_, {:user, "Hello"}, %{turn_number: 1}},
                 {_, {:system, "Before the status", :info}},
                 {note_id, {:system, note_text, :warning}}
               ] =
                 seeded_messages(intent, panel.transcript)

        assert card_text == note_text
        {card_id, note_id, note_text}
      end

      assert {card_id, note_id, "Original"} = live.(capture.(left))
      assert {other_card, other_note, "Independent"} = live.(capture.(right))
      assert other_card != card_id
      assert other_note != note_id

      :ok = SemanticUIRegistry.register_many(left, source, declarations.("Revised"))
      assert {^card_id, ^note_id, "Original"} = live.(captured)
      assert {^card_id, ^note_id, "Revised"} = live.(capture.(left))

      :ok = SemanticUIRegistry.unregister_source(left, source)
      withdrawn = capture.(left)
      assert withdrawn.frame.extension_panels == []

      assert [{_, {:user, "Hello"}, %{turn_number: 1}}] =
               seeded_messages(withdrawn, panel.transcript)

      assert {^other_card, ^other_note, "Independent"} = live.(capture.(right))
    end

    test "carries occurred_at_unix_ms on annotated transcript entries and omits it when absent" do
      session = fake_session_pid()
      at = ~U[2026-12-20 18:15:30.456Z]
      style = {nil, %{}, fn _message, _id, _syntax -> nil end}

      source =
        SourceTranscript.new([], at, make_ref())
        |> SourceTranscript.append(MingaAgent.TranscriptEntry.occurring({:user, "Hello"}, at))

      {:snapshot, snapshot} = SourceTranscript.since(source, :snapshot)

      projection =
        TranscriptProjection.replace(
          TranscriptProjection.new(),
          snapshot.entries,
          snapshot.pinned_ids,
          snapshot.cursor,
          style
        )

      panel = Panel.install_transcript(Panel.new(), projection, :keep)
      model = session |> context(panel) |> AgentChatBuilder.build()

      assert [{1, {:user, "Hello"}, presentation} | _rest] = model.resident_messages
      assert presentation.occurred_at_unix_ms == DateTime.to_unix(at, :millisecond)
      assert presentation.turn_number == 1

      plain_panel = synced_panel([{:user, "Legacy"}])
      plain_model = session |> context(plain_panel) |> AgentChatBuilder.build()
      assert [{1, {:user, "Legacy"}, plain_presentation} | _rest] = plain_model.resident_messages
      assert plain_presentation.occurred_at_unix_ms == nil
      assert plain_presentation.turn_number == 1
    end

    test "assigns authoritative 1-based user turn_number across tools, sent_now, clear-chat cuts, and pinned rows" do
      session = fake_session_pid()
      at = ~U[2026-12-20 18:15:30.456Z]
      style = {nil, %{}, fn _message, _id, _syntax -> nil end}

      tool = %MingaAgent.ToolCall{
        id: "tc-1",
        name: "read_file",
        args: %{"path" => "lib/a.ex"},
        status: :complete,
        collapsed: true
      }

      source =
        SourceTranscript.new([], at, make_ref())
        |> SourceTranscript.append({:user, "First prompt"})
        |> SourceTranscript.append({:tool_call, tool})
        |> SourceTranscript.append({:assistant, "First reply"})
        |> SourceTranscript.append({:user, "Second prompt"})
        |> SourceTranscript.append({:user, "Follow-up sent now", [], :sent_now})
        |> SourceTranscript.append({:assistant, "Second reply"})
        |> SourceTranscript.append({:user, "Third prompt"})
        |> SourceTranscript.toggle_pin(4)

      {:snapshot, snapshot} = SourceTranscript.since(source, :snapshot)

      projection =
        TranscriptProjection.replace(
          TranscriptProjection.new(),
          snapshot.entries,
          snapshot.pinned_ids,
          snapshot.cursor,
          style
        )

      full_panel = Panel.install_transcript(Panel.new(), projection, :keep)
      full_model = session |> context(full_panel) |> AgentChatBuilder.build()

      turn_numbers = fn messages ->
        for msg <- messages, into: %{} do
          case msg do
            {id, _body, pres} -> {id, pres.turn_number}
            {id, _body} -> {id, nil}
          end
        end
      end

      assert %{
               1 => 1,
               2 => nil,
               3 => nil,
               4 => 2,
               5 => nil,
               6 => nil,
               7 => 3
             } = turn_numbers.(full_model.resident_messages)

      # Hide entries 0..5 via /clear-chat display_start (cut = 6).
      # Pinned Turn 2 (id 4) moves ahead of the hidden separator while keeping turn_number 2,
      # and visible Turn 3 (id 7) keeps turn_number 3 instead of resetting to 1.
      cleared_panel = Panel.set_display_start(full_panel, 6)
      cleared_model = session |> context(cleared_panel) |> AgentChatBuilder.build()
      cleared_turns = turn_numbers.(cleared_model.resident_messages)

      assert cleared_turns[4] == 2
      assert cleared_turns[7] == 3
      refute Map.has_key?(cleared_turns, 1)
    end

    test "a streamed text batch sends only the changed tail entry within the epoch" do
      frame = streamed_frame(100)

      # Entries after the revised tail are resent unchanged; history is not.
      assert %{mode: 1, trim_front: 0, base_count: 100} = frame
      assert frame.epoch == frame.seed_epoch
      assert [{101, body} | _enrichments] = frame.entries
      assert body == AgentChatMessageCodec.encode_message_body({:assistant, "Streaming reply"})
    end

    test "streamed frame bytes do not grow with retained transcript length" do
      small = streamed_frame(100)
      large = streamed_frame(10_000)

      assert %{mode: 1, base_count: 10_000} = large
      assert large.count == small.count
      assert large.seed_bytes > 100 * small.seed_bytes / 2
      assert byte_size(large.frame) == byte_size(small.frame)
    end
  end

  # Seeds a resident transcript of `history` user entries plus a streaming
  # assistant tail, then applies one streamed text batch the way
  # StreamEventWorkflow does and encodes the following frame.
  defp streamed_frame(history) do
    session = fake_session_pid()
    style = {nil, %{}, fn _message, _id, _syntax -> nil end}
    turns = Enum.map(1..history, &{:user, "turn #{&1}"})

    source =
      turns
      |> SourceTranscript.new(~U[2026-01-01 00:00:00Z], make_ref())
      |> SourceTranscript.append({:assistant, "Streaming"})

    {:snapshot, snapshot} = SourceTranscript.since(source, :snapshot)

    projection =
      TranscriptProjection.replace(
        TranscriptProjection.new(),
        snapshot.entries,
        snapshot.pinned_ids,
        snapshot.cursor,
        style
      )

    panel = Panel.install_transcript(Panel.new(), projection, :keep)
    seed_model = session |> context(panel) |> AgentChatBuilder.build()
    {seed, caches} = AgentTranscriptEncoder.encode(seed_model, Caches.new())
    assert %{mode: 0, count: count} = decode_transcript(seed)
    # Registry transcript enrichments may follow the conversation entries.
    assert count >= history + 1

    streamed = SourceTranscript.append_stream_tail(source, :assistant, [" reply"])
    {:changes, changes} = SourceTranscript.since(streamed, snapshot.cursor)

    {streamed_projection, :follow} =
      TranscriptProjection.apply_changes(projection, changes, :follow, style)

    streamed_panel =
      panel
      |> Panel.install_transcript(streamed_projection, :keep)
      |> Panel.bump_message_version()

    model = session |> context(streamed_panel) |> AgentChatBuilder.build()
    {frame, _caches} = AgentTranscriptEncoder.encode(model, caches)

    frame
    |> decode_transcript()
    |> Map.merge(%{
      frame: frame,
      seed_bytes: byte_size(seed),
      seed_epoch: seed_model.transcript_epoch
    })
  end

  defp decode_transcript(<<0xB9, len::32, _details::binary-size(len), rest::binary>>),
    do: decode_transcript(rest)

  defp decode_transcript(<<_op, len::32, payload::binary-size(len)>>) do
    <<1, mode, epoch::32, _truncated, rest::binary>> = payload

    {header, rest} =
      case {mode, rest} do
        {0, <<count::32, rest::binary>>} ->
          {%{trim_front: 0, base_count: 0, count: count}, rest}

        {1, <<trim::32, base::32, count::32, rest::binary>>} ->
          {%{trim_front: trim, base_count: base, count: count}, rest}
      end

    entries =
      for <<id::32, body_len::32, body::binary-size(body_len) <- rest>>, do: {id, body}

    Map.merge(header, %{mode: mode, epoch: epoch, entries: entries})
  end

  defp message_summary({id, {:assistant, text}}), do: {id, :assistant, text}
  defp message_summary({id, {:system, text, _level}}), do: {id, :system, text}
  defp message_summary({id, {:user, text}}), do: {id, :user, text}
  defp message_summary({id, {kind, _, _}}), do: {id, kind, nil}

  defp remote_pid do
    node = "remote@host"
    :erlang.binary_to_term(<<131, 88, 119, byte_size(node), node::binary, 1::32, 0::32, 1::32>>)
  end

  defp synced_panel(messages, opts \\ []) do
    projection = TranscriptFixture.projection(messages, opts)

    Panel.new()
    |> Panel.install_transcript(projection, :keep)
    |> maybe_set_panel_scroll(Keyword.get(opts, :scroll))
  end

  defp maybe_set_panel_scroll(panel, nil), do: panel
  defp maybe_set_panel_scroll(panel, scroll), do: Panel.set_scroll(panel, scroll)

  defp context(session, panel, opts \\ []) do
    window = Window.new_agent_chat(1, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)

    state =
      TestHelpers.base_state(
        [port_manager: nil] ++ Keyword.take(opts, [:backend, :capabilities, :panel_publication])
      )

    agent_ui =
      %UIState{panel: panel}
      |> PromptBuffer.ensure()
      |> PromptBuffer.insert_char(Keyword.get(opts, :draft, ""))
      |> UIState.restore_chat(Keyword.get(opts, :lifecycle, {:conversation, session}))

    agent_ui =
      case Keyword.fetch(opts, :connection) do
        {:ok, connection} -> UIState.project_connection(agent_ui, connection)
        :error -> agent_ui
      end

    agent_ui = UIState.install_queue(agent_ui, Keyword.get(opts, :queue, agent_ui.queue))

    windows = Windows.set_map(state.workspace.windows, %{1 => window})

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.set_buffers(Buffers.set_active_override(state.workspace.buffers, nil))
      |> SessionState.set_agent_ui(agent_ui)
      |> SessionState.set_keymap_scope(:agent)

    shell = state.shell_runtime.state
    agent = Keyword.get(opts, :agent, TraditionalState.agent(shell))
    shell = TraditionalState.replace_agent(shell, agent)

    state = %{
      state
      | workspace: workspace,
        interaction:
          case Keyword.fetch(opts, :editing_model) do
            {:ok, model} ->
              MingaEditor.State.Interaction.new(
                editing_model: model,
                options_server:
                  Keyword.get(opts, :options_server, state.interaction.options_server)
              )

            :error ->
              state.interaction
          end,
        appearance:
          Appearance.select_theme(
            state.appearance,
            Keyword.get(opts, :theme, state.appearance.theme)
          )
    }

    entry = Conversation.new("fixture-agent", agent_ui)
    entry = if is_pid(session), do: Conversation.attach(entry, session), else: entry
    state = Conversations.open(state, entry)

    # Capture live status before attaching the identity-only session for Content and emit.
    input = state |> PanelOffers.capture() |> Input.from_editor_state() |> Layout.put()
    frame = %{input.intent.frame | shell_state: shell}
    intent = admit_seed(%{input.intent | frame: frame}, panel.transcript)
    input = %{input | intent: intent, workspace: intent.workspace}
    {[_content], _cursor, input} = Content.build_agent_chat_content(input, Layout.get(input))
    Context.from_input(input)
  end

  # The renderer admits the transcript with the same intent that carries its decorations.
  defp admit_seed(intent, projection) do
    {:ok, root} = AgentChatBuilder.admit(nil, TranscriptUpdate.seed(projection, 0), intent)
    Intent.with_agent_transcript(intent, root)
  end

  defp intent_panel(intent), do: intent.workspace.agent_ui.panel

  defp seeded_messages(intent, projection) do
    {:ok, root} = AgentChatBuilder.admit(nil, TranscriptUpdate.seed(projection, 0), intent)
    resident_messages(root)
  end

  defp resident_messages(root) do
    {messages, _truncated?} = MingaEditor.RenderModel.UI.AgentChatResident.resident_messages(root)
    messages
  end

  describe "transcript focus" do
    test "emits focus when transcript owns keys and suppresses it when composer, question, queue, approval, or another surface competes" do
      session = fake_session_pid()

      base_panel = %{
        synced_panel([{:user, "hi"}])
        | input_focused: false,
          focused_transcript_item: {10, 1},
          rail_toggle_entry_id: 4,
          rail_toggle_gen: 2,
          scroll_cmd: :page_down,
          scroll_gen: 5
      }

      # Active transcript focus
      model = context(session, base_panel) |> AgentChatBuilder.build()

      assert model.transcript_focus == %{
               focused_entry_id: 10,
               focused_block_index: 1,
               rail_toggle_entry_id: 4,
               rail_toggle_gen: 2,
               scroll_cmd: :page_down,
               scroll_gen: 5
             }

      # Suppressed while composer holds focus (still carries rail toggle and scroll signals)
      composer = context(session, %{base_panel | input_focused: true}) |> AgentChatBuilder.build()

      assert composer.transcript_focus == %{
               focused_entry_id: 0,
               focused_block_index: -1,
               rail_toggle_entry_id: 4,
               rail_toggle_gen: 2,
               scroll_cmd: :page_down,
               scroll_gen: 5
             }

      # Suppressed while a question card is pending
      q_target = %MingaAgent.Question.Target{
        session_id: "fixture-agent",
        request_id: "request",
        checkpoint_id: "checkpoint",
        tool_call_id: "question"
      }

      {:ok, question} = MingaAgent.Question.new("Pick one?", ["A", "B"])
      q_agent = AgentState.project_question(%AgentState{}, session, {q_target, question})
      with_q = context(session, base_panel, agent: q_agent) |> AgentChatBuilder.build()

      assert with_q.transcript_focus == %{
               focused_entry_id: 0,
               focused_block_index: -1,
               rail_toggle_entry_id: 4,
               rail_toggle_gen: 2,
               scroll_cmd: :page_down,
               scroll_gen: 5
             }

      # Suppressed while queue surface is focused
      origin = {"fixture-agent", session, "fixture-agent"}

      focused_queue =
        %MingaEditor.Agent.QueueSurface{}
        |> MingaEditor.Agent.QueueSurface.bind(origin)
        |> MingaEditor.Agent.QueueSurface.open(:transcript)

      with_queue = context(session, base_panel, queue: focused_queue) |> AgentChatBuilder.build()

      assert with_queue.transcript_focus == %{
               focused_entry_id: 0,
               focused_block_index: -1,
               rail_toggle_entry_id: 4,
               rail_toggle_gen: 2,
               scroll_cmd: :page_down,
               scroll_gen: 5
             }

      # Suppressed while an approval card is waiting
      approval_target = ApprovalTarget.new("session-A", "request-1", "tool-1")

      approval =
        PublicApproval.new(
          approval_target,
          "shell",
          %{"command" => "mix test"},
          Preview.new(:command, "mix test", [])
        )

      a_agent =
        AgentState.set_pending_approval(%AgentState{}, PendingApproval.new(session, approval))

      with_approval = context(session, base_panel, agent: a_agent) |> AgentChatBuilder.build()

      assert with_approval.transcript_focus == %{
               focused_entry_id: 0,
               focused_block_index: -1,
               rail_toggle_entry_id: 4,
               rail_toggle_gen: 2,
               scroll_cmd: :page_down,
               scroll_gen: 5
             }

      # Suppressed when focus_owner surface is not :agent
      other_ctx = context(session, base_panel)
      other_ctx = put_in(other_ctx.intent.frame.focus_owner.surface, :editor)

      assert AgentChatBuilder.build(other_ctx).transcript_focus == %{
               focused_entry_id: 0,
               focused_block_index: -1,
               rail_toggle_entry_id: 4,
               rail_toggle_gen: 2,
               scroll_cmd: :page_down,
               scroll_gen: 5
             }

      # Emits focus while transcript search is active (`surface == :search` and `panel.search != nil`)
      searching_panel = %{
        base_panel
        | search: %{
            query: "foo",
            matches: [{10, 0, 3}],
            current: 0,
            saved_scroll: 0,
            saved_pinned: false,
            saved_focus: nil,
            saved_anchor: nil,
            input_active: true
          }
      }

      search_ctx = context(session, searching_panel)
      search_ctx = put_in(search_ctx.intent.frame.focus_owner.surface, :search)

      assert AgentChatBuilder.build(search_ctx).transcript_focus == %{
               focused_entry_id: 10,
               focused_block_index: 1,
               rail_toggle_entry_id: 4,
               rail_toggle_gen: 2,
               scroll_cmd: :page_down,
               scroll_gen: 5
             }

      # Still emits transcript_focus when only scroll_gen is nonzero
      scroll_only_panel = %{
        base_panel
        | input_focused: true,
          focused_transcript_item: nil,
          rail_toggle_entry_id: 0,
          rail_toggle_gen: 0,
          scroll_cmd: :bottom,
          scroll_gen: 3
      }

      assert context(session, scroll_only_panel)
             |> AgentChatBuilder.build()
             |> Map.fetch!(:transcript_focus) == %{
               focused_entry_id: 0,
               focused_block_index: -1,
               rail_toggle_entry_id: 0,
               rail_toggle_gen: 0,
               scroll_cmd: :bottom,
               scroll_gen: 3
             }

      # Returns nil when unfocused and no rail toggle or scroll command has occurred
      idle_panel = %{
        base_panel
        | focused_transcript_item: nil,
          rail_toggle_entry_id: 0,
          rail_toggle_gen: 0,
          scroll_cmd: :none,
          scroll_gen: 0
      }

      assert context(session, idle_panel)
             |> AgentChatBuilder.build()
             |> Map.fetch!(:transcript_focus) == nil
    end

    test "working_folder propagates from frame intent and omits during ephemeral preview" do
      session = fake_session_pid()

      folder = %{
        kind: :project,
        label: "Project · minga",
        path: "/Users/me/code/minga",
        detail: "",
        can_move?: true,
        remote_host: "",
        remote_status: :local
      }

      base_ctx = context(session, %Panel{})
      frame = %{base_ctx.intent.frame | conversation_working_folder: folder}
      ctx = %{base_ctx | intent: %{base_ctx.intent | frame: frame}}

      assert AgentChatBuilder.build(ctx).working_folder == folder
    end
  end

  test "retained partial grep with usable matches reports partial results instead of failure" do
    session = fake_session_pid()
    {:ok, range} = Range.new(:requested, :items, 0, 2, :unknown)
    matches = "design/boards/a.html:1:match one\ndesign/boards/b.html:2:match two"
    {:ok, output} = Output.new(matches, {:incomplete, :capture_byte_limit}, range)

    tc = %{
      ToolCall.new("grep-1", "grep", %{"pattern" => "match", "path" => "design/boards"})
      | status: :error,
        is_error: true,
        collapsed: true,
        result: matches,
        output: output
    }

    panel = synced_panel([{:tool_call, tc}], styled_messages: [nil])
    model = context(session, panel) |> AgentChatBuilder.build()
    assert {1, {:tool_call, %ToolCallView{} = view}} = List.first(model.resident_messages)
    assert view.step =~ "Partial results · output limit reached"
    refute view.step =~ "Could not search"
    assert view.state == :stopped
    refute view.is_error
    refute view.collapsed
    assert view.result =~ "Partial results · output limit reached"
    assert view.result =~ "Narrow"
    assert view.result =~ "design/boards/a.html:1:match one"
  end

  test "plain partial grep with retained prefix reports partial results and preserves matches" do
    session = fake_session_pid()

    raw =
      "Search capture incomplete (capture_byte_limit). Retained prefix:\nfoo.ex:10:needle\nbar.ex:20:needle"

    tc = %{
      ToolCall.new("grep-2", "grep", %{"pattern" => "needle", "path" => "."})
      | status: :error,
        is_error: true,
        collapsed: true,
        result: raw
    }

    panel = synced_panel([{:tool_call, tc}], styled_messages: [nil])
    model = context(session, panel) |> AgentChatBuilder.build()
    assert {1, {:tool_call, %ToolCallView{} = view}} = List.first(model.resident_messages)
    assert view.step =~ "Partial results · output limit reached"
    refute view.step =~ "Could not search"
    assert view.state == :stopped
    refute view.is_error
    refute view.collapsed
    assert view.result =~ "Narrow"
    assert view.result =~ "foo.ex:10:needle"
    refute view.result =~ "Search capture incomplete (capture_byte_limit)"

    styled = MingaEditor.AgentLifecycle.style_message({:tool_call, tc}, 1, %{})
    panel_styled = synced_panel([{:tool_call, tc}], styled_messages: [styled])
    model_styled = context(session, panel_styled) |> AgentChatBuilder.build()

    assert {1, {:styled_tool_call, %ToolCallView{} = styled_view, styled_lines}} =
             List.first(model_styled.resident_messages)

    wire =
      AgentChatMessageCodec.encode_message_body({:styled_tool_call, styled_view, styled_lines})

    assert wire =~ "Partial results · output limit reached"
    assert wire =~ "Narrow"
    assert wire =~ "foo.ex:10:needle"
    refute wire =~ "Search capture incomplete (capture_byte_limit)"
  end

  test "zero-match incomplete grep with Output stays failed instead of partial results" do
    session = fake_session_pid()
    {:ok, range} = Range.new(:requested, :items, 0, 0, :unknown)
    raw = "Search capture incomplete (capture_byte_limit). Retained prefix:\n"
    {:ok, output} = Output.new(raw, {:incomplete, :capture_byte_limit}, range)

    tc = %{
      ToolCall.new("grep-4", "grep", %{"pattern" => "absent", "path" => "."})
      | status: :error,
        is_error: true,
        collapsed: false,
        result: raw,
        output: output
    }

    panel = synced_panel([{:tool_call, tc}], styled_messages: [nil])
    model = context(session, panel) |> AgentChatBuilder.build()
    assert {1, {:tool_call, %ToolCallView{} = view}} = List.first(model.resident_messages)
    assert view.step =~ "Could not search"
    assert view.state == :failed
    assert view.is_error
  end

  test "genuine grep errors stay distinct and failed" do
    session = fake_session_pid()

    tc = %{
      ToolCall.new("grep-3", "grep", %{"pattern" => "[unclosed", "path" => "."})
      | status: :error,
        is_error: true,
        collapsed: false,
        result: "Search failed: regex parse error"
    }

    panel = synced_panel([{:tool_call, tc}], styled_messages: [nil])
    model = context(session, panel) |> AgentChatBuilder.build()
    assert {1, {:tool_call, %ToolCallView{} = view}} = List.first(model.resident_messages)
    assert view.step =~ "Could not search"
    assert view.state == :failed
    assert view.is_error
    assert view.result == "Search failed: regex parse error"
  end

  test "stopping? projects only an in-flight stop request matching the displayed stop target" do
    session = fake_session_pid()
    other_session = fake_session_pid()
    target = {"session-A", "turn-1"}
    panel = synced_panel([])

    agent =
      %AgentState{}
      |> AgentState.set_status(:thinking)
      |> AgentState.project_stop_target(session, target)

    base_ctx = context(session, panel, agent: agent)
    assert AgentChatBuilder.build(base_ctx).stopping? == false

    stopping_ctx =
      put_in(
        base_ctx.intent.frame.agent_stopping?,
        true
      )

    assert AgentChatBuilder.build(stopping_ctx).stopping? == true

    # Without a matching stop_target (already settled or another session), stopping? is false.
    no_target_ctx =
      context(session, panel, agent: AgentState.set_status(%AgentState{}, :thinking))

    no_target_stopping_ctx = put_in(no_target_ctx.intent.frame.agent_stopping?, true)
    assert AgentChatBuilder.build(no_target_stopping_ctx).stopping? == false

    other_agent =
      %AgentState{}
      |> AgentState.set_status(:thinking)
      |> AgentState.project_stop_target(other_session, target)

    other_ctx = context(session, panel, agent: other_agent)

    assert AgentChatBuilder.build(put_in(other_ctx.intent.frame.agent_stopping?, true)).stopping? ==
             false
  end

  test "draft_attachment_items projects saved text snapshots with 1-based row_id" do
    session = fake_session_pid()
    panel = synced_panel([])

    ref1 = %MingaAgent.Tool.Output.Reference{
      token: "tok-1",
      sha256: "abc",
      bytes: 420,
      media_type: "text/plain"
    }

    ref2 = %MingaAgent.Tool.Output.Reference{
      token: "tok-2",
      sha256: "def",
      bytes: 128,
      media_type: "text/plain"
    }

    save = %MingaEditor.Agent.DraftSave{
      target: {session, "conv-1"},
      buffer: panel.prompt_buffer,
      request: {:ready, 1, nil},
      offer: 99,
      attachments: [
        {:file, "/tmp/notes.md", "notes.md", "abc", {:snapshot, ref1}},
        {:selection, "lib/app.ex", "lib/app.ex:1-4", "def", {:snapshot, ref2}}
      ]
    }

    ctx = context(session, panel)

    ctx = %{
      ctx
      | workspace: %{ctx.workspace | agent_ui: %{ctx.workspace.agent_ui | draft_save: save}}
    }

    model = AgentChatBuilder.build(ctx)

    assert model.draft_attachment_count == 2
    assert model.draft_attachment_offer == 99

    assert model.draft_attachment_items == [
             %{row_id: 1, kind: :file, label: "notes.md", byte_size: 420},
             %{row_id: 2, kind: :selection, label: "lib/app.ex:1-4", byte_size: 128}
           ]
  end

  describe "model routing and ambient pressure" do
    test "projects secret-free route, credential profile, capabilities, and >= 75% high-pressure flag" do
      session = fake_session_pid()
      selection = ModelSelectionFixture.selection()

      conn = %ConnectionSnapshot{
        target: ConnectionTarget.new(session, "sess-1", nil, make_ref()),
        credential_readiness: :configured,
        model_selection: selection,
        provider_id: "native",
        provider_display_name: "Native",
        provider_model_name: selection.route.model_id,
        provider_model_label: selection.route.display_name,
        provider_thinking_level: selection.policy.reasoning.effort,
        provider_thinking_levels: selection.policy.reasoning.options,
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }

      below_threshold =
        synced_panel([])
        |> Map.put(:context_estimate, 74_000)
        |> Map.put(:context_window, 100_000)

      model_below =
        context(session, below_threshold, connection: conn)
        |> AgentChatBuilder.build()

      assert model_below.model_routing.route_label =~ "Openai"
      assert model_below.model_routing.credential_profile == "openai · API key (env)"
      assert model_below.model_routing.context_pressure_percent == 74
      assert model_below.model_routing.context_pressure_high? == false
      assert model_below.model_routing.session_details_hint =~ "u"

      at_threshold = %{below_threshold | context_estimate: 75_000}

      model_high =
        context(session, at_threshold, connection: conn)
        |> AgentChatBuilder.build()

      assert model_high.model_routing.context_pressure_percent == 75
      assert model_high.model_routing.context_pressure_high? == true
    end

    test "extension provider model_routing reflects provider_images?" do
      session = fake_session_pid()

      base = %ConnectionSnapshot{
        target: ConnectionTarget.new(session, "sess-ext", nil, make_ref()),
        credential_readiness: :configured,
        model_selection: nil,
        provider_id: "claude-code",
        provider_display_name: "Claude Code",
        provider_model_name: "sonnet",
        provider_model_label: "Sonnet",
        provider_thinking_level: nil,
        provider_thinking_levels: [],
        provider_images?: true,
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }

      panel = synced_panel([])
      with_images = context(session, panel, connection: base) |> AgentChatBuilder.build()
      assert with_images.model_routing.route_label == "Extension (Claude Code)"
      assert with_images.model_routing.credential_profile == "Extension-managed"
      assert with_images.model_routing.capabilities_label == "Tools · Vision/Images"

      no_images =
        context(session, panel, connection: %{base | provider_images?: false})
        |> AgentChatBuilder.build()

      assert no_images.model_routing.capabilities_label == "Tools · No images"
    end

    test "usage_view preserves explicit token and cost provenance" do
      session = fake_session_pid()

      usage =
        MingaAgent.TurnUsage.new(100, 50, 0, 0, 0.0,
          tokens_provenance: :reported,
          cost_provenance: :unknown
        )

      panel = synced_panel([{:usage, usage}])

      model = context(session, panel) |> AgentChatBuilder.build()

      [{_id, {:usage, %Minga.RenderModel.UI.AgentChat.Usage{} = view}}] =
        model.resident_messages

      assert view.tokens_provenance == :reported
      assert view.cost_provenance == :unknown
    end
  end

  defp stop_hints(model), do: Enum.filter(model.composer_hints, &match?({_keys, "stop"}, &1))

  defp fake_session_pid do
    pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> send(pid, :stop) end)
    pid
  end
end
