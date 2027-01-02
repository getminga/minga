defmodule MingaEditor.RenderModel.UI.BuilderTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Publication
  alias Minga.RenderModel
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.View
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.Builder
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow, as: Sessions
  alias MingaEditor.UI.Picker.CommandSource

  describe "build_ui/1" do
    test "returns a UI struct with theme, notifications and search populated" do
      ctx = build_minimal_context()
      ui = Builder.build_ui(ctx)

      assert %RenderModel.UI{} = ui
      assert %Minga.RenderModel.UI.Theme{} = ui.theme
      assert ui.theme.name == ctx.intent.frame.theme.name
      assert is_list(ui.theme.color_slots)
      assert %Minga.RenderModel.UI.Notifications{} = ui.notifications
      assert ui.notifications.items == []
      assert %Minga.RenderModel.UI.SearchState{} = ui.search_state
      assert ui.search_state.active == false

      for surface <- [:output, :install_output, :observatory, :edit_timeline] do
        assert %{offer: 0} = Enum.find(ui.structured_lists, &(&1.surface_id == surface))
      end
    end

    @tag :tmp_dir
    test "stock Sessions stays visible when focus moves to the right outline", %{tmp_dir: dir} do
      {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))

      assert :ok =
               Sidebar.register(host, :config,
                 id: "outline",
                 display_name: "Outline",
                 placement: :right,
                 visible?: true,
                 snapshot: %{rows: [%{id: "row", text: "Row"}]}
               )

      sessions_opts = [config_dir: dir, saved_sessions: []]

      state =
        TestHelpers.gui_state(rendering: :disabled, panel_publication: host)
        |> Sessions.open(sessions_opts)
        |> View.capture()

      assert sidebar_focus(state) == %{sidebar: true, sidebar_right: false}

      assert :ok = Sidebar.focus(host, :config, "outline")
      state = View.capture(state)
      assert sidebar_focus(state) == %{sidebar: false, sidebar_right: true}

      state = state |> Sessions.open(sessions_opts) |> View.capture()
      assert sidebar_focus(state) == %{sidebar: true, sidebar_right: false}

      assert {:ok, covered} = PickerUI.open_result(state, CommandSource)
      assert sidebar_focus(covered) == %{sidebar: false, sidebar_right: false}

      uncovered = ModalWorkflow.dismiss(covered)
      assert sidebar_focus(uncovered) == %{sidebar: true, sidebar_right: false}
    end

    # The builder fills UI fields from the emit context; values are stubs here.
    defp build_minimal_context do
      TestHelpers.base_state(port_manager: nil)
      |> Context.from_editor_state()
    end
  end

  defp sidebar_focus(state) do
    ui = state |> Context.from_editor_state() |> Builder.build_ui()

    for %{surface_id: :extension_sidebar, placement: placement, offer: offer, focused?: focused?} <-
          ui.structured_lists,
        offer > 0,
        into: %{},
        do: {placement, focused?}
  end
end
