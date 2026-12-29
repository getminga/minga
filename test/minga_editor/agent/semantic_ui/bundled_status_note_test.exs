defmodule MingaEditor.Agent.SemanticUI.BundledStatusNoteTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.{CodeLease, ContributionCleanup, InvocationContext, Manifest, Publication}
  alias Minga.RenderModel.UI.AgentChat.{ApprovalView, ToolCallView, Usage}
  alias Minga.RenderModel.UI.Action
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Text
  alias MingaEditor.Agent.SemanticUI.BundledStatusNote
  alias MingaEditor.Agent.SemanticUI.Entry
  alias MingaEditor.Agent.SemanticUI.Registry
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State, as: EditorState

  setup do
    {:ok, table} =
      Minga.Extension.Publication.host(
        start_supervised!({Minga.Extension.Publication, name: nil})
      )

    :ok = Minga.Extension.Publication.attach(table, self())
    %{table: table}
  end

  test "declares a bundled transcript enrichment with editor action metadata" do
    assert BundledStatusNote.source() == {:bundle, :agent_status_note}
    assert BundledStatusNote.entry_id() == "agent-status-note"

    assert [entry] = BundledStatusNote.entries()

    assert %{
             id: "agent-status-note",
             surface: :transcript_enrichment,
             target: :agent_chat,
             priority: 10,
             payload: {:system, "Agent UI registry online", :info},
             actions: [action]
           } = entry

    assert action.id == "open_agent"
    assert action.label == "Open agent panel"
    assert action.kind == :primary
    assert action.editor_action == :toggle_agent_split
    assert action.payload == %{source: "agent-status-note"}
  end

  test "default registry does not seed the bundled status note into live sessions" do
    assert Registry.get(Registry.default_table(), BundledStatusNote.entry_id()) == nil
  end

  test "bundled transcript enrichment can be explicitly registered and dispatched", %{
    table: table
  } do
    :ok = Registry.register_many(table, BundledStatusNote.source(), BundledStatusNote.entries())

    assert %Entry{
             source: {:bundle, :agent_status_note},
             id: "agent-status-note",
             actions: [%Action{id: "open_agent"}]
           } = Registry.get(table, BundledStatusNote.entry_id())

    assert [{_id, {:system, "Agent UI registry online", :info}}] =
             Registry.transcript_enrichments(table)
  end

  test "source cleanup removes enrichments and actions", %{table: table} do
    source = BundledStatusNote.source()
    entries = BundledStatusNote.entries()

    :ok = Registry.register_many(table, source, entries)
    assert_received {:extension_publication_changed, _epoch}
    assert [_note] = Registry.transcript_enrichments(table)

    assert :ok = Registry.unregister_source(table, source)
    assert_received {:extension_publication_changed, _epoch}
    assert Registry.transcript_enrichments(table) == []

    state = base_state(table)

    assert Registry.dispatch_action(table, state, BundledStatusNote.entry_id(), "open_agent", %{}) ==
             state
  end

  test "rejects callback handlers so semantic actions stay code-lease free", %{table: table} do
    assert {:error, {:unsupported, :handler}} =
             Registry.register(table, {:bundle, :leased_action}, %{
               id: "leased-action",
               surface: :dashboard_section,
               payload: [%Text{text: "bad"}],
               actions: [%{id: "callback", label: "Callback", handler: {__MODULE__, :run}}]
             })
  end

  test "a rejected multi-surface batch preserves all three entries and offered actions", %{
    table: host
  } do
    source = {:bundle, :batch}

    panel = %{
      id: "panel",
      surface: :panel,
      payload: %Minga.RenderModel.UI.ExtensionPanel.Panel{
        title: "Panel",
        panel_id: "panel",
        extension: "Batch",
        position: :right,
        size: {:lines, 3},
        content: [%Text{text: "Before"}],
        visible?: true
      },
      actions: [%{id: "select", label: "Select register", editor_action: :toggle_agent_split}]
    }

    dashboard = %{id: "dashboard", surface: :dashboard_section, payload: [%Text{text: "Board"}]}
    transcript = %{id: "note", surface: :transcript_enrichment, payload: {:system, "Note", :info}}
    :ok = Registry.register_many(host, source, [panel, dashboard, transcript])
    assert_received {:extension_publication_changed, _}
    before = Registry.all(host)
    {version, cards} = Minga.Extension.Publication.visible_panels(host)

    assert {:error, {:duplicate_agent_ui_id, "panel", :same_batch}} =
             Registry.register_many(host, source, [%{panel | actions: []}, panel])

    assert {:error, {:invalid_payload, :dashboard_section}} =
             Registry.register_many(host, source, [
               %{panel | actions: []},
               %{dashboard | payload: [:invalid]}
             ])

    for malformed <- [
          {:thinking, "Too long", true, 0x1_0000_0000},
          {:tool_call, %ToolCallView{status: :unknown}},
          {:styled_tool_call, %ToolCallView{preview_lines: [:unexpected]}, []},
          {:approval_tool_call,
           %ApprovalView{
             tool_call_id: "tool",
             session_id: "session",
             request_id: "request",
             actions: [%{key: "y", label: "Approve", decision: :unknown}]
           }},
          {:user, "image", [%{label: "image", media_type: "image/png", filename: 10}]},
          {:styled_assistant, [[{"text", 0x100_0000, 0, 0}]]},
          {:usage, %Usage{cost: 10_000.0}}
        ] do
      assert {:error, {:invalid_payload, :transcript_enrichment}} =
               Registry.register_many(host, source, [
                 %{panel | actions: []},
                 %{transcript | payload: malformed}
               ])
    end

    assert Registry.all(host) == before
    assert Minga.Extension.Publication.visible_panels(host) == {version, cards}
    refute_received {:extension_publication_changed, _}

    assert :ok =
             Registry.register_many(host, source, [%{dashboard | payload: [%Text{text: "After"}]}])

    assert_received {:extension_publication_changed, _}
    assert [%Entry{id: "dashboard", payload: [%Text{text: "After"}]}] = Registry.all(host)
    assert Registry.transcript_enrichments(host) == []
    assert Registry.get(host, "panel") == nil

    assert {_, [%{value: %Entry{id: "dashboard"}}]} =
             Minga.Extension.Publication.visible_panels(host)
  end

  test "equal local IDs remain separate by source and surface through batch replacement", %{
    table: host
  } do
    source = {:bundle, :shared}
    other = {:bundle, :other}
    board = %{id: "status", surface: :dashboard_section, payload: [%Text{text: "Board"}]}
    note = %{id: "status", surface: :transcript_enrichment, payload: {:system, "Note", :info}}
    old_note = %{note | id: "old"}

    assert :ok = Registry.register_many(host, source, [board, note, old_note])
    assert :ok = Registry.register(host, other, %{board | payload: [%Text{text: "Other"}]})
    assert Registry.get(host, "status") == nil

    assert {:error, {:ambiguous_agent_ui_id, "status"}} =
             Registry.publish(host, source, "status", [%Text{text: "Ambiguous"}], nil)

    assert {:error, {:ambiguous_agent_ui_id, "status"}} =
             Registry.unregister(host, source, "status")

    assert :ok =
             Registry.publish(
               host,
               source,
               {:dashboard_section, "status"},
               [%Text{text: "Current"}],
               nil
             )

    assert :ok = Registry.register_many(host, source, [note])
    assert Registry.get(host, "old") == nil

    assert [%Entry{source: ^other, payload: [%Text{text: "Other"}]}] =
             Registry.entries(host, :dashboard_section)

    assert [%Entry{source: ^source, id: "status"}] =
             Registry.entries(host, :transcript_enrichment)

    assert :ok = Registry.unregister(host, source, {:transcript_enrichment, "status"})
    assert %Entry{source: ^other} = Registry.get(host, "status")
  end

  test "delayed declaration initialization cannot replay over publication or withdrawal", %{
    table: host
  } do
    name = :semantic_manifest_order
    source = {:extension, name}
    admission = start_supervised!({CodeLease, name: name})

    initial = %{
      id: "start",
      surface: :transcript_enrichment,
      payload: {:system, "Startup", :info}
    }

    manifest = %Manifest{
      name: name,
      version: "1.0.0",
      source: :module,
      agent_ui_metadata: [initial]
    }

    activate = fn ->
      {:ok, origin} = CodeLease.prepare_publication(source, [__MODULE__], host, server: admission)
      :ok = CodeLease.activate_source(source, [__MODULE__], server: admission)
      origin
    end

    send_manifest = fn origin ->
      send(
        Registry,
        {:minga_event, :extension_agent_contributions_started,
         %{publication: origin, manifest: manifest}}
      )

      :sys.get_state(Registry)
    end

    first = activate.()
    send_manifest.(first)
    assert %Entry{payload: {:system, "Startup", :info}} = Registry.get(host, "start")

    :ok =
      InvocationContext.with_publication(source, first, fn ->
        Registry.register_many(source, [%{initial | payload: {:system, "Current", :info}}])
      end)

    send_manifest.(first)
    assert %Entry{payload: {:system, "Current", :info}} = Registry.get(host, "start")

    {:ok, token} = CodeLease.quiesce_source(source, server: admission)
    :ok = CodeLease.complete_unload(token, server: admission)
    :ok = Publication.retire(first)
    second = activate.()

    :ok =
      InvocationContext.with_publication(source, second, fn ->
        Registry.unregister(source, "start")
      end)

    send_manifest.(second)
    assert Registry.get(host, "start") == nil
  end

  test "contribution cleanup unregisters the bundled semantic source", %{table: table} do
    :ok = Registry.register_many(table, BundledStatusNote.source(), BundledStatusNote.entries())

    assert :ok =
             ContributionCleanup.unregister_source(BundledStatusNote.source(),
               callbacks: %{agent_semantic_ui_registry: &Registry.unregister_source(table, &1)}
             )

    assert Registry.transcript_enrichments(table) == []
  end

  defp base_state(table) do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      extension_surfaces: %MingaEditor.State.ExtensionSurfaces{panel_publication: table},
      workspace: %SessionState{}
    }
  end
end
