defmodule MingaEditor.Extension.PanelOffersTest do
  use ExUnit.Case, async: true
  use Minga.Test.EditorCase

  alias Minga.Command.Registry, as: CommandsRegistry

  alias Minga.Extension.{
    CallbackInvoker,
    CodeLease,
    ContributionCleanup,
    InvocationContext,
    Manifest,
    Panel,
    Publication
  }

  alias Minga.Extension.Instance.{Artifact, Contributions}
  alias Minga.Frontend.Adapter.GUI.PopoverCardEncoder
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Text
  alias Minga.RenderModel.UI.PopoverCard
  alias Minga.Test.CallCounter
  alias Minga.Test.HeadlessPort
  alias Minga.Test.Storyboard.Render, as: StoryboardRender
  alias MingaEditor.Agent.SemanticUI.Registry
  alias MingaEditor.Editing
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.{AsyncJob, PanelOffers}
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Frontend.Protocol.GUI
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.RenderModel.UI.PopoverCardBuilder
  alias MingaEditor.RenderPipeline.TestHelpers

  @name :panel_offers_test
  @source {:extension, @name}

  setup do
    host = start_host()

    admission =
      start_supervised!(
        {CodeLease, name: :"panel_offers_lease_#{System.unique_integer([:positive])}"}
      )

    %{host: host, admission: admission, origin: activate(host, admission)}
  end

  test "the two projected refresh controls dispatch once to their own contribution", %{
    host: host,
    origin: origin
  } do
    publish_pair(origin, self())
    captured = TestHelpers.base_state(panel_publication: host) |> PanelOffers.capture()
    [build, release] = cards(captured)
    assert GuiActionHandler.dispatch(captured, click(build)) == captured
    refute_received {:panel_called, _, _}
    state = present(captured)
    assert build.card_id != release.card_id
    assert build.offer != release.offer
    assert [%{action_id: "refresh"}, %{action_id: "", label: "Run tests"}] = build.actions
    assert [%{action_id: "refresh"}, %{action_id: "", label: "Deploy"}] = release.actions

    GuiActionHandler.dispatch(state, click(build))
    assert_received {:panel_called, :build, "status"}
    refute_received {:panel_called, _, _}

    assert GuiActionHandler.dispatch(
             state,
             {:surface_action_payload, 131, release.offer, "refresh", 0, 0, ""}
           ) == state

    refute_received {:panel_called, _, _}

    GuiActionHandler.dispatch(state, click(release))
    assert_received {:panel_called, :release, "status"}
    refute_received {:panel_called, _, _}

    for bad <- ["", "rerun", "deploy", "unoffered", <<0xFF>>] do
      assert GuiActionHandler.dispatch(state, {:surface_action, 131, build.offer, bad, 0}) ==
               state

      assert GuiActionHandler.dispatch(
               state,
               {:surface_action_payload, 131, release.offer, bad, 0, 0, ""}
             ) == state
    end

    assert GUI.decode_gui_action(0x89, <<131, build.offer::64, 0, 0::64>>) == :error
    assert GUI.decode_gui_action(0x8A, <<131, build.offer::64, 0, 0::64, 0::64, 0::16>>) == :error
    refute_received {:panel_called, _, _}
  end

  test "rejecting partial semantic views and actions preserves both live cards", %{
    host: host,
    origin: origin
  } do
    publish_pair(origin, self())
    state = TestHelpers.base_state(panel_publication: host) |> capture_and_present()
    [build, semantic] = cards(state)

    in_context(origin, fn ->
      assert :ok =
               Registry.register(@source, %{
                 id: "note",
                 surface: :transcript_enrichment,
                 payload: {:assistant, "Last good note"}
               })

      for {kind, module} <- [
            usage: Minga.RenderModel.UI.AgentChat.Usage,
            tool_call: Minga.RenderModel.UI.AgentChat.ToolCallView,
            approval_tool_call: Minga.RenderModel.UI.AgentChat.ApprovalView
          ] do
        assert {:error, {:invalid_payload, :transcript_enrichment}} =
                 Registry.publish(@source, "note", {kind, %{__struct__: module}})
      end

      assert {:error, {:invalid, :action}} =
               Registry.publish(@source, "status", [%Text{text: "Replacement"}], [
                 %{__struct__: Minga.RenderModel.UI.Action}
               ])
    end)

    assert %{payload: {:assistant, "Last good note"}} = Registry.get(host, "note")
    assert %{payload: [%Text{text: "Release"}]} = Registry.get(host, "status")
    assert [^build, ^semantic] = cards(PanelOffers.capture(state))

    GuiActionHandler.dispatch(state, click(build))
    assert_received {:panel_called, :build, "status"}
    GuiActionHandler.dispatch(state, click(semantic))
    assert_received {:panel_called, :release, "status"}
  end

  test "a committed footer distinguishes plain, Unicode and empty input across two offers" do
    {ctx, _host, origin} =
      start_panel_editor("Native actions", capabilities: StoryboardRender.capabilities(:macos))

    publish_pair(origin, self())
    decomposed = "e\u0301\0"
    metadata = %{notify: self(), private: :callback_data}

    actions = [
      %{id: "plain", label: "Refresh", payload: metadata},
      %{
        id: "refresh",
        label: "Refresh",
        payload: metadata,
        native_input: {:payload, 7, 9, decomposed}
      },
      %{id: "empty", label: "Refresh", payload: metadata, native_input: {:payload, 0, 6, ""}},
      %{id: "disabled", label: "Refresh", enabled?: false, native_input: {:payload, 0, 6, ""}}
    ]

    options = %{
      title: "Declared input",
      actions: actions,
      action_handler: {__MODULE__, :report_input}
    }

    :ok = in_context(origin, fn -> Panel.set(@name, "status", options) end)

    state =
      wait_until(ctx, fn state ->
        Enum.any?(cards(state), fn card ->
          card.title == "Declared input" and
            Map.has_key?(state.extension_surfaces.displayed_panel_offers, card.offer)
        end)
      end)

    [build, release] = cards(state)

    assert Enum.map(build.actions, &{&1.action_id, &1.native_input}) == [
             {"plain", :simple},
             {"refresh", {:payload, 7, 9, decomposed}},
             {"empty", {:payload, 0, 6, ""}},
             {"", :simple}
           ]

    suffix =
      <<2, 1, 7::64, 9::64, byte_size(decomposed)::16, decomposed::binary, 2, 0::64, 6::64,
        0::16>>

    bytes = PopoverCardEncoder.encode_command(build)
    assert binary_part(bytes, byte_size(bytes) - byte_size(suffix), byte_size(suffix)) == suffix

    for event <- [
          {:surface_action, 131, build.offer, "refresh", 0},
          payload_click(build, "refresh", 7, 9, "é\0"),
          payload_click(build, "refresh", 8, 9, decomposed),
          payload_click(build, "refresh", 7, 8, decomposed),
          payload_click(build, "plain", 0, 0, ""),
          payload_click(build, "disabled", 0, 6, ""),
          payload_click(release, "refresh", 7, 9, decomposed)
        ] do
      send_gui_action_sync(ctx, event)
    end

    refute_received {:native_panel_called, _, _, _, _}
    refute_received {:panel_called, _, _}

    send_gui_action_sync(ctx, {:surface_action, 131, build.offer, "plain", 0})
    assert_received {:native_panel_called, "plain", 0, :simple, :callback_data}

    held = payload_click(build, "refresh", 7, 9, decomposed)
    send_gui_action_sync(ctx, held)

    assert_received {:native_panel_called, "refresh", 7, {:payload, 7, 9, ^decomposed},
                     :callback_data}

    send_gui_action_sync(ctx, payload_click(build, "empty", 0, 6, ""))
    assert_received {:native_panel_called, "empty", 0, {:payload, 0, 6, ""}, :callback_data}
    send_gui_action_sync(ctx, click(release))
    assert_received {:panel_called, :release, "status"}

    reordered =
      actions
      |> Enum.reverse()
      |> Enum.map(fn
        %{id: "refresh"} = action -> %{action | native_input: {:payload, 7, 9, "new"}}
        action -> action
      end)

    :ok =
      in_context(origin, fn -> Panel.set(@name, "status", %{options | actions: reordered}) end)

    state =
      wait_until(ctx, fn state ->
        case cards(state) do
          [%{offer: offer}, _] when offer != build.offer ->
            Map.has_key?(state.extension_surfaces.displayed_panel_offers, offer)

          _ ->
            false
        end
      end)

    [replacement, ^release] = cards(state)
    assert replacement.card_id == build.card_id
    send_gui_action_sync(ctx, held)
    send_gui_action_sync(ctx, payload_click(replacement, "refresh", 7, 9, decomposed))
    refute_received {:native_panel_called, _, _, _, _}
    send_gui_action_sync(ctx, payload_click(replacement, "refresh", 7, 9, "new"))
    assert_received {:native_panel_called, "refresh", 7, {:payload, 7, 9, "new"}, :callback_data}
    refute_received {:native_panel_called, _, _, _, _}
  end

  for branch <- [:handler, :command] do
    @tag branch: branch
    test "an in-flight #{branch} click cannot run after host loss during admission", %{
      host: host,
      origin: origin,
      branch: branch
    } do
      command_registry = start_command_registry()
      reporter = self()

      case branch do
        :handler ->
          in_context(origin, fn ->
            :ok = Panel.set(@name, "status", ordinary(reporter, {__MODULE__, :build_action}))
          end)

        :command ->
          :ok =
            CommandsRegistry.register(
              command_registry,
              :panel_refresh,
              "Refresh build",
              fn state ->
                send(reporter, :late_command)
                state
              end
            )

          publish_command(origin)
      end

      state = command_state(host, command_registry)
      [card] = cards(state)
      admission = origin.admission
      assert :ok = :sys.suspend(admission)

      click_task =
        Task.async(fn ->
          receive do: (:click -> GuiActionHandler.dispatch(state, click(card)))
        end)

      click_pid = click_task.pid

      try do
        :erlang.trace(click_pid, true, [:send])
        send(click_pid, :click)

        assert_receive {:trace, ^click_pid, :send,
                        {:"$gen_call", _, {:admit, {:ordinary, @source, _}, _, _, :panel_action}},
                        ^admission}

        assert :ok = GenServer.stop(host.owner, :normal)
      after
        :sys.resume(admission)
      end

      assert ^state = Task.await(click_task)
      refute_received :late_command
      refute_received {:panel_called, _, _}
    end
  end

  test "a hidden and reopened card cannot authorize queued actions even before a recapture", %{
    host: host,
    origin: origin
  } do
    publish_pair(origin, self())
    presented = TestHelpers.base_state(panel_publication: host) |> capture_and_present()
    [build, release] = cards(presented)

    in_context(origin, fn ->
      :ok = Panel.hide(@name, "status")
      assert GuiActionHandler.dispatch(presented, click(build)) == presented
      :ok = Panel.show(@name, "status")
    end)

    assert GuiActionHandler.dispatch(presented, click(build)) == presented
    reopened = capture_and_present(presented)
    assert [new_build, ^release] = cards(reopened)
    assert new_build.card_id == build.card_id
    assert new_build.offer != build.offer
    assert GuiActionHandler.dispatch(reopened, click(build)) == reopened
    refute_received {:panel_called, _, _}
    GuiActionHandler.dispatch(reopened, click(new_build))
    assert_received {:panel_called, :build, "status"}
  end

  test "a queued click and publish are inert on owner loss and a same-name replacement stays isolated" do
    {endpoint, host, origin} = start_panel_editor("First editor")
    publish_pair(origin, self())
    other = start_editor("Other editor")
    other_host = editor_state(other).extension_surfaces.panel_publication
    sibling_source = {:bundle, :other_editor}

    :ok =
      Registry.register(other_host, sibling_source, %{
        id: "status",
        surface: :dashboard_section,
        payload: [%Text{text: "Other editor"}]
      })

    assert [%{blocks: [%{text: "Other editor"}]}] = cards(editor_state(other))

    first = await_panel_frame(endpoint)
    [first_build, _] = cards(first)
    editor = endpoint.editor
    editor_ref = Process.monitor(editor)
    :ok = :sys.suspend(editor)
    send(editor, {:minga_input, {:gui_action, click(first_build)}})
    :ok = GenServer.stop(host.owner, :normal)

    assert {:error, :publication_host_unavailable} =
             in_context(origin, fn -> Panel.set(@name, "status", %{title: "Stale"}) end)

    assert_receive {:DOWN, ^editor_ref, :process, ^editor, _}
    refute_received {:panel_called, _, _}

    assert {:ok, replacement} = MingaEditor.GenerationSupervisor.editor_owner(endpoint.generation)
    endpoint = %{endpoint | editor: replacement}
    new_host = editor_state(endpoint).extension_surfaces.panel_publication
    assert new_host.epoch != host.epoch
    retire(origin)
    replacement_origin = activate(new_host, origin.admission)
    publish_pair(replacement_origin, self())
    [new_card, _] = cards(await_panel_frame(endpoint))
    assert new_card.offer != first_build.offer
    send_gui_action_sync(endpoint, click(first_build))
    refute_received {:panel_called, _, _}
    assert [%{blocks: [%{text: "Other editor"}]}] = cards(editor_state(other))
  end

  test "losing the effect scheduler replaces the publication and retires its queued offers" do
    admission = start_lease()
    first_editor = start_editor("First")
    sibling = start_editor("Sibling")
    first_host = editor_state(first_editor).extension_surfaces.panel_publication
    sibling_host = editor_state(sibling).extension_surfaces.panel_publication
    origin = activate(first_host, admission)
    sibling_origin = activate(sibling_host, start_lease())
    publish_pair(origin, self())
    publish_pair(sibling_origin, self())

    first = await_panel_frame(first_editor)
    [first_card, _] = cards(first)
    [sibling_card, _] = cards(await_panel_frame(sibling))

    host_ref = Process.monitor(first_host.owner)
    editor_ref = Process.monitor(first_editor.editor)
    Process.exit(first.effect_scheduler |> GenServer.whereis(), :kill)
    assert_receive {:DOWN, ^host_ref, :process, _, _}
    assert_receive {:DOWN, ^editor_ref, :process, _, _}

    assert {:ok, new_editor} =
             MingaEditor.GenerationSupervisor.editor_owner(first_editor.generation)

    replacement = %{first_editor | editor: new_editor}
    new_host = editor_state(replacement).extension_surfaces.panel_publication
    assert new_host.epoch != first_host.epoch
    assert {_, []} = Publication.visible_panels(new_host)

    assert {:error, :publication_host_unavailable} =
             in_context(origin, fn -> Panel.set(@name, "status", %{title: "Old"}) end)

    retire(origin)
    new_origin = activate(new_host, admission)
    publish_pair(new_origin, self())
    [fresh_card, _] = cards(await_panel_frame(replacement))
    assert fresh_card.offer > first_card.offer

    for {editor, card} <- [
          {replacement, first_card},
          {replacement, fresh_card},
          {sibling, sibling_card}
        ] do
      send_gui_action_sync(editor, click(card))
    end

    assert_received {:panel_called, :build, "status"}
    assert_received {:panel_called, :build, "status"}
    refute_received {:panel_called, _, _}
  end

  test "an idle editor presents and withdraws cards without another input" do
    {ctx, _host, origin} =
      start_panel_editor("Idle",
        record_packets: true,
        capabilities: StoryboardRender.capabilities(:macos)
      )

    ref = HeadlessPort.prepare_await(ctx.port)
    publish_pair(origin, self())
    assert {:ok, _} = HeadlessPort.collect_frame(ref)

    [build, release] = cards(editor_state(ctx))
    captured = HeadlessPort.packets(ctx.port)

    for card <- [build, release] do
      assert Enum.any?(
               captured,
               &(:binary.match(&1, PopoverCardEncoder.encode_command(card)) != :nomatch)
             )
    end

    ref = HeadlessPort.prepare_await(ctx.port)
    retire(origin)
    assert {:ok, _} = HeadlessPort.collect_frame(ref)
    assert cards(editor_state(ctx)) == []

    packets = HeadlessPort.packets(ctx.port)

    for card <- [build, release] do
      hide = PopoverCardEncoder.encode_command(PopoverCard.hidden(:extension_panel, card.card_id))
      assert Enum.any?(packets, &(:binary.match(&1, hide) != :nomatch))
    end
  end

  test "a fixed visible card set does not read hidden transcript entries or recopy its cards", %{
    host: host,
    origin: origin
  } do
    publish_pair(origin, self())
    captured = TestHelpers.base_state(panel_publication: host) |> PanelOffers.capture()
    [build, release] = cards(captured)

    notes =
      for i <- 1..150 do
        %{
          id: "note-#{i}",
          surface: :transcript_enrichment,
          payload: {:system, "Hidden #{i}", :info}
        }
      end

    assert :ok = Registry.register_many(host, {:bundle, :hidden_notes}, notes)

    for {module, function, arity} <- [
          {Publication, :transcript, 1},
          {Publication, :semantic_entries, 2},
          {Publication, :visible_panels, 1}
        ] do
      assert {0, recaptured} =
               CallCounter.count({module, function, arity}, fn ->
                 PanelOffers.capture(captured)
               end)

      assert [^build, ^release] = cards(recaptured)
    end
  end

  test "a displayed command cannot run a replacement registration", %{host: host, origin: origin} do
    command_registry = start_command_registry()
    owner = self()

    :ok =
      CommandsRegistry.register(command_registry, :panel_refresh, "Before", fn state ->
        send(owner, :original_registration)
        state
      end)

    publish_command(origin)
    state = command_state(host, command_registry)
    [presented] = cards(state)
    GuiActionHandler.dispatch(state, click(presented))
    assert_received :original_registration

    :ok =
      CommandsRegistry.register(command_registry, :panel_refresh, "After", fn state ->
        send(owner, :replacement_registration)
        state
      end)

    assert GuiActionHandler.dispatch(state, click(presented)) == state
    refute_received :replacement_registration

    publish_command(origin, "New card revision")
    updated = capture_and_present(state)
    [new_card] = cards(updated)
    GuiActionHandler.dispatch(updated, click(new_card))
    assert_received :replacement_registration
  end

  test "Ex wrappers are not panel commands and an intrinsic register action stays usable", %{
    host: host,
    origin: origin
  } do
    attrs = %{
      title: "Select a register",
      actions: [
        %{id: "refresh", label: "Select register", editor_action: {:select_register, "b"}}
      ]
    }

    in_context(origin, fn ->
      assert :ok = Panel.set(@name, "status", attrs)

      for command <- [
            {:ex_command, :panel_refresh, []},
            {:execute_ex_command, {:panel_refresh, []}}
          ] do
        assert {:error, {:unsupported, :editor_action}} =
                 Panel.set(@name, "status", %{
                   attrs
                   | actions: [%{id: "refresh", label: "Run Ex command", editor_action: command}]
                 })
      end
    end)

    state = TestHelpers.base_state(panel_publication: host) |> capture_and_present()
    [card] = cards(state)
    assert [%{label: "Select register"}] = card.actions
    assert state |> GuiActionHandler.dispatch(click(card)) |> Editing.active_register() == "b"
  end

  test "an extension command registered to a different host cannot receive this editor state", %{
    host: host,
    origin: origin
  } do
    elsewhere = start_host()
    command_registry = start_command_registry()
    other_admission = start_lease()
    activate(elsewhere, other_admission)
    register_extension_command(command_registry, other_admission)
    publish_command(origin)
    scheduler = start_scheduler()
    state = command_state(host, command_registry, scheduler)
    [card] = cards(state)

    assert GuiActionHandler.dispatch(state, click(card)) == state
    refute EffectScheduler.active_source?(scheduler, @source)
  end

  test "a command-launched job cannot deliver its result after panel withdrawal", %{
    host: host,
    origin: origin
  } do
    command_registry = start_command_registry()
    register_extension_command(command_registry, origin.admission)
    publish_command(origin)
    scheduler = start_scheduler()
    state = command_state(host, command_registry, scheduler)
    [card] = cards(state)
    state = GuiActionHandler.dispatch(state, click(card))
    assert_receive {:started_panel_work, worker}

    in_context(origin, fn -> :ok = Panel.hide(@name, "status") end)
    send(worker, :finish_panel_work)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{value: {:completed, :finished}} = outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    assert {^state, %{value: {:stale, :panel_changed}} = stale} = AsyncJob.apply(state, outcome)
    EffectScheduler.finalize(scheduler, stale)
    refute_received {:result_started, _}
  end

  test "callback admission after leasing rechecks the offer seen before the card changed", %{
    host: host,
    origin: origin
  } do
    publish_result_card(origin)
    {_, [%{key: key, revision: revision}]} = Publication.visible_panels(host)
    state = TestHelpers.base_state(panel_publication: host)
    owner = self()
    worker_module = __MODULE__.Worker

    delivery =
      Task.async(fn ->
        :ok = Publication.attach(host, self())
        assert Publication.current?(host, key, revision)
        send(owner, :checked_offer)
        receive do: (:continue_delivery -> :ok)

        InvocationContext.with_panel({origin, {key, revision}}, :result, fn ->
          CallbackInvoker.invoke_in_activation(
            origin.source,
            origin.activation,
            worker_module,
            :on_result,
            [state, {:completed, :finished}, :erlang.term_to_binary({owner, :notify})],
            :async_job_result,
            origin.admission
          )
        end)
      end)

    assert_receive :checked_offer
    in_context(origin, fn -> :ok = Panel.hide(@name, "status") end)
    send(delivery.pid, :continue_delivery)

    assert {:error, {:source_unavailable, @source, ^worker_module, :on_result, :panel_changed}} =
             Task.await(delivery)

    refute_received {:panel_work_delivered, _}
  end

  test "a queued panel worker cannot start on a replacement within its still-live activation", %{
    host: host,
    origin: origin
  } do
    publish_result_card(origin)
    {_, [%{key: key, revision: revision}]} = Publication.visible_panels(host)
    scope = {origin, {key, revision}}
    worker = __MODULE__.Worker

    in_context(origin, fn -> :ok = Panel.set(@name, "status", %{title: "Replacement"}) end)

    assert {:error, {:source_unavailable, @source, ^worker, :run, :panel_changed}} =
             InvocationContext.with_panel(scope, :worker, fn ->
               CallbackInvoker.invoke_in_activation(
                 origin.source,
                 origin.activation,
                 worker,
                 :run,
                 [:erlang.term_to_binary({self(), :notify})],
                 :async_job,
                 origin.admission
               )
             end)

    refute_received {:started_panel_work, _}
  end

  test "an abandoned admission cannot strand the guard on the still-live editor", %{
    host: host,
    origin: origin
  } do
    :ok = Publication.attach(host, self())

    in_context(origin, fn ->
      :ok = Panel.set(@name, "status", ordinary(self(), {__MODULE__, :start_work}))
    end)

    scheduler = start_scheduler()

    state =
      TestHelpers.base_state(panel_publication: host, effect_scheduler: scheduler)
      |> capture_and_present()

    [card] = cards(state)
    first = completed_job(state, scheduler, card)

    :ok = :sys.suspend(host.owner)

    try do
      assert {^state, ^first} = AsyncJob.apply(state, first)
      refute_received {:panel_work_delivered, _}
    after
      :sys.resume(host.owner)
      EffectScheduler.finalize(scheduler, first)
    end

    second = completed_job(state, scheduler, card)
    assert {^state, ^second} = AsyncJob.apply(state, second)
    assert_received {:panel_work_delivered, {:completed, :finished}}
    refute_received {:panel_work_delivered, _}
    EffectScheduler.finalize(scheduler, second)
  end

  test "a current result can refresh its own card and return editor state" do
    {endpoint, host, origin} = start_panel_editor("Build")
    editor = begin_result(endpoint, origin)
    send(editor, :publish_result)
    assert_receive {:result_publication, :ok}
    send(editor, :return_result)

    assert Editing.active_register(editor_state(endpoint)) == "q"
    assert [%{value: %{panel: %{title: "Result"}}}] = elem(Publication.visible_panels(host), 1)
  end

  test "a card replacement after result admission rejects its publication and returned state" do
    {endpoint, host, origin} = start_panel_editor("Build")
    before = Editing.active_register(editor_state(endpoint))
    editor = begin_result(endpoint, origin)
    in_context(origin, fn -> :ok = Panel.set(@name, "status", %{title: "New build"}) end)
    send(editor, :publish_result)
    assert_receive {:result_publication, {:error, :stale_contribution}}
    send(editor, :return_result)

    assert Editing.active_register(editor_state(endpoint)) == before
    assert [%{value: %{panel: %{title: "New build"}}}] = elem(Publication.visible_panels(host), 1)
  end

  test "a later foreign replacement discards returned state even after an authorized refresh" do
    {endpoint, host, origin} = start_panel_editor("Build")
    before = Editing.active_register(editor_state(endpoint))
    editor = begin_result(endpoint, origin)
    send(editor, :publish_result)
    assert_receive {:result_publication, :ok}
    assert [%{value: %{panel: %{title: "Result"}}}] = elem(Publication.visible_panels(host), 1)

    in_context(origin, fn ->
      :ok = Panel.remove(@name, "status")
      :ok = Panel.set(@name, "status", %{title: "Result"})
    end)

    send(editor, :return_result)
    assert Editing.active_register(editor_state(endpoint)) == before
    assert [%{value: %{panel: %{title: "Result"}}}] = elem(Publication.visible_panels(host), 1)
  end

  test "quiescing one host stops its worker without touching the other editor's same-source job" do
    {first, _host, origin} = start_panel_editor("Build")
    {sibling, _sibling_host, sibling_origin} = start_panel_editor("Sibling")

    endpoints =
      for {endpoint, owner} <- [{first, origin}, {sibling, sibling_origin}] do
        in_context(owner, fn ->
          :ok = Panel.set(@name, "status", ordinary(self(), {__MODULE__, :start_work}))
        end)

        [card] = cards(await_panel_frame(endpoint))
        send(endpoint.editor, {:minga_input, {:gui_action, click(card)}})
        assert_receive {:started_panel_work, worker}
        {worker, Process.monitor(worker)}
      end

    [{worker, worker_ref}, {other_worker, other_ref}] = endpoints
    assert {:ok, _token} = CodeLease.quiesce_source(@source, server: origin.admission)
    retired = CodeLease.retired_publication(@source, server: origin.admission)

    assert :ok =
             ContributionCleanup.finalize_source(@source, :editor_effects,
               context: %{publication: retired}
             )

    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}
    send(other_worker, :finish_panel_work)
    assert_receive {:panel_work_delivered, {:completed, :finished}}
    Process.demonitor(other_ref, [:flush])
  end

  test "a blocked job runs off the editor and cannot complete against a replaced card", %{
    host: host,
    origin: origin
  } do
    tasks = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())

    :ok =
      in_context(origin, fn ->
        Panel.set(@name, "status", ordinary(self(), {__MODULE__, :start_work}))
      end)

    state =
      TestHelpers.base_state(panel_publication: host, effect_scheduler: scheduler)
      |> capture_and_present()

    [card] = cards(state)

    state = GuiActionHandler.dispatch(state, click(card))
    assert_receive {:started_panel_work, worker}
    refute worker == self()

    :ok =
      in_context(origin, fn ->
        Panel.set(
          @name,
          "status",
          ordinary(self(), {__MODULE__, :build_action}) |> Map.put(:title, "Replacement")
        )
      end)

    send(worker, :finish_panel_work)
    assert_receive {:worker_publication, {:error, :publication_context_unavailable}}

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{value: {:completed, :finished}} = outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    assert {^state, stale} = AsyncJob.apply(state, outcome)
    assert stale.value == {:stale, :panel_changed}
    EffectScheduler.finalize(scheduler, stale)
    refute_received {:panel_work_delivered, _}
  end

  defmodule Worker do
    @behaviour AsyncJob.Handler

    @impl true
    def run(args) do
      {owner, _kind} = :erlang.binary_to_term(args)
      send(owner, {:started_panel_work, self()})

      receive do
        :finish_panel_work ->
          send(
            owner,
            {:worker_publication, Panel.set(:panel_offers_test, "status", %{title: "Worker"})}
          )

          {:ok, :finished}
      end
    end

    @impl true
    def on_result(state, value, args) do
      case :erlang.binary_to_term(args) do
        {owner, :notify} ->
          send(owner, {:panel_work_delivered, value})
          state

        {owner, :wait_result} ->
          send(owner, {:result_started, self()})

          receive do
            :publish_result ->
              result = Panel.set(:panel_offers_test, "status", %{title: "Result"})
              send(owner, {:result_publication, result})
          end

          receive do
            :return_result -> Editing.set_active_register(state, "q")
          end
      end
    end
  end

  @doc "Proposes the blocked job used to observe panel replacement."
  @spec start_work(MingaEditor.State.t(), String.t(), map()) :: AsyncJob.result()
  def start_work(state, "refresh", %{payload: %{notify: pid}}),
    do: AsyncJob.propose(state, Worker, :erlang.term_to_binary({pid, :notify}), key: :panel)

  @doc "Proposes a job whose result waits at both publication and return."
  @spec start_result_work(MingaEditor.State.t(), String.t(), map()) :: AsyncJob.result()
  def start_result_work(state, "refresh", %{payload: %{notify: pid}}),
    do: AsyncJob.propose(state, Worker, :erlang.term_to_binary({pid, :wait_result}), key: :panel)

  @doc "Command schema loaded through the extension's runtime registration path."
  @spec __command_schema__() :: [Minga.Extension.command_spec()]
  def __command_schema__,
    do: [{:panel_refresh, "Refresh", [execute: {__MODULE__, :command_work}]}]

  @doc "Proposes a job returned through the registered command path."
  @spec command_work(MingaEditor.State.t()) :: term()
  def command_work(state) do
    {:ok, job} =
      AsyncJob.propose(state, Worker, :erlang.term_to_binary({self(), :wait_result}), key: :panel)

    {:schedule, state, job}
  end

  @doc "Reports a click on the build card."
  @spec build_action(MingaEditor.State.t(), String.t(), map()) :: MingaEditor.State.t()
  def build_action(state, "refresh", %{contribution_id: id, payload: %{notify: pid}}) do
    send(pid, {:panel_called, :build, id})
    state
  end

  @doc "Reports a click on the release card."
  @spec release_action(MingaEditor.State.t(), String.t(), map()) :: MingaEditor.State.t()
  def release_action(state, "refresh", %{contribution_id: id, payload: %{notify: pid}}) do
    send(pid, {:panel_called, :release, id})
    state
  end

  @doc "Reports the declared input independently of private callback metadata."
  @spec report_input(MingaEditor.State.t(), String.t(), map()) :: MingaEditor.State.t()
  def report_input(state, id, %{row_id: row, payload: %{notify: pid, private: private}} = context) do
    send(pid, {:native_panel_called, id, row, Map.get(context, :native_input, :simple), private})
    state
  end

  defp start_command_registry do
    name = :"panel_commands_#{System.unique_integer([:positive])}"
    start_supervised!({CommandsRegistry, name: name})
    name
  end

  defp start_lease do
    name = :"panel_leases_#{System.unique_integer([:positive])}"
    start_supervised!(Supervisor.child_spec({CodeLease, name: name}, id: name))
  end

  defp start_scheduler do
    tasks = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())
    scheduler
  end

  defp register_extension_command(command_registry, admission) do
    artifact = %Artifact{
      source: @source,
      module: __MODULE__,
      owned_modules: [__MODULE__, Worker],
      manifest: %Manifest{name: @name, source: :module, version: "1.0.0"},
      child_spec: %{},
      restart: :temporary
    }

    :ok =
      Contributions.restore_after_config_reset(@name, artifact, [],
        code_lease: admission,
        command_registry: command_registry
      )
  end

  defp completed_job(state, scheduler, card) do
    GuiActionHandler.dispatch(state, click(card))
    assert_receive {:started_panel_work, worker}
    send(worker, :finish_panel_work)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{value: {:completed, :finished}} = outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    outcome
  end

  defp begin_result(endpoint, origin) do
    publish_result_card(origin)
    [card] = cards(await_panel_frame(endpoint))
    editor = endpoint.editor
    send(editor, {:minga_input, {:gui_action, click(card)}})
    assert_receive {:started_panel_work, worker}
    send(worker, :finish_panel_work)
    assert_receive {:result_started, ^editor}
    editor
  end

  defp publish_result_card(origin) do
    in_context(origin, fn ->
      :ok = Panel.set(@name, "status", ordinary(self(), {__MODULE__, :start_result_work}))
    end)
  end

  defp publish_command(origin, title \\ "Build command") do
    in_context(origin, fn ->
      :ok =
        Panel.set(@name, "status", %{
          title: title,
          actions: [%{id: "refresh", label: "Refresh build", editor_action: :panel_refresh}]
        })
    end)
  end

  defp command_state(host, command_registry, scheduler \\ nil) do
    state = TestHelpers.base_state(panel_publication: host, effect_scheduler: scheduler)

    %{state | interaction: %{state.interaction | command_registry: command_registry}}
    |> capture_and_present()
  end

  defp start_panel_editor(content, opts \\ []) do
    endpoint = start_editor(content, opts)
    host = editor_state(endpoint).extension_surfaces.panel_publication
    {endpoint, host, activate(host, start_lease())}
  end

  defp start_host do
    pid = start_supervised!(Supervisor.child_spec({Publication, name: nil}, id: make_ref()))
    {:ok, host} = Publication.host(pid)
    host
  end

  defp activate(host, admission) do
    {:ok, origin} =
      CodeLease.prepare_publication(@source, [__MODULE__, Worker], host, server: admission)

    :ok = CodeLease.activate_source(@source, [__MODULE__, Worker], server: admission)
    origin
  end

  defp retire(origin) do
    {:ok, token} = CodeLease.quiesce_source(origin.source, server: origin.admission)
    :ok = CodeLease.complete_unload(token, server: origin.admission)
    :ok = Publication.retire(origin)
  end

  defp in_context(origin, fun), do: InvocationContext.with_publication(origin.source, origin, fun)

  defp publish_pair(origin, pid) do
    in_context(origin, fn ->
      :ok = Panel.set(@name, "status", ordinary(pid, {__MODULE__, :build_action}))

      :ok =
        Registry.register(@source, %{
          id: "status",
          surface: :dashboard_section,
          payload: [%Text{text: "Release"}],
          action_handler: {__MODULE__, :release_action},
          actions: [
            %{id: "refresh", label: "Refresh release", payload: %{notify: pid}},
            %{id: "deploy", label: "Deploy", enabled?: false}
          ]
        })
    end)
  end

  defp ordinary(pid, handler) do
    %{
      title: "Build",
      action_handler: handler,
      actions: [
        %{id: "refresh", label: "Refresh build", payload: %{notify: pid}},
        %{id: "rerun", label: "Run tests", enabled?: false}
      ]
    }
  end

  defp capture_and_present(state), do: state |> PanelOffers.capture() |> present()

  defp present(state), do: PanelOffers.frame_applied(state, PanelOffers.frame_binding(state))

  defp await_panel_frame(endpoint) do
    wait_until(
      endpoint,
      &(cards(&1) != [] and
          Enum.all?(cards(&1), fn card ->
            Map.has_key?(&1.extension_surfaces.displayed_panel_offers, card.offer)
          end))
    )
  end

  defp cards(state),
    do:
      state
      |> Context.from_editor_state()
      |> PopoverCardBuilder.build()
      |> Enum.filter(&(&1.surface_id == :extension_panel))

  defp click(card), do: {:surface_action, 131, card.offer, hd(card.actions).action_id, 0}

  defp payload_click(card, id, row, aux, bytes) do
    assert {:ok, event} =
             GUI.decode_gui_action(
               0x8A,
               <<131, card.offer::64, byte_size(id), id::binary, row::64, aux::64,
                 byte_size(bytes)::16, bytes::binary>>
             )

    event
  end
end
