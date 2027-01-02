defmodule MingaEditor.Shell.Traditional.ModelineInspectionTest do
  use ExUnit.Case, async: true

  alias Minga.Config.LoadFailure
  alias MingaEditor.HoverPopup
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Modeline
  alias MingaEditor.Shell.Traditional.ModelineInspection
  alias MingaEditor.StatusBar.Data

  import MingaEditor.RenderPipeline.TestHelpers

  test "unfolds grouped system notices into individual rows with exact actionable commands" do
    state = base_state()

    lsp = %{
      state.lsp
      | status: :error,
        server_statuses: %{{:elixir_ls, "/repo"} => {:crashed, :exit, make_ref()}}
    }

    failure = %LoadFailure{
      path: "/project/config.exs",
      message: "unexpected token",
      detail: "unexpected token",
      line: 1
    }

    feedback = %{state.feedback | config_problem: {failure, "notif-1"}}
    parser = %{state.parser | parser_status: :unavailable}

    state = %{state | lsp: lsp, feedback: feedback, parser: parser}

    # Confirm the status bar itself groups these into one compact `N notices` segment.
    bar_data = state |> Data.from_state() |> Data.to_modeline_data()
    %{left: left, right: right} = Modeline.gui_segments(bar_data, state.appearance.theme)

    assert Enum.any?(
             left ++ right,
             &(&1.id == :notices and &1.text == "3 notices" and &1.drop == 0)
           )

    # Opening Inspect Modeline (SPC h m) unfolds every individual notice and action.
    opened = ModelineInspection.open(state)
    popup = Runtime.state(opened.shell_runtime).hover_popup

    text =
      Enum.map_join(popup.content_lines, "\n", fn {runs, _kind} ->
        Enum.map_join(runs, "", &elem(&1, 0))
      end)

    refute text =~ "3 notices"
    assert text =~ "elixir_ls failed"
    assert text =~ "SPC c l i"
    assert text =~ "Config did not load, using defaults: unexpected token"
    assert text =~ "SPC f p"
    assert text =~ "Parser failed"

    # Each unfolded row retains its exact target rather than pointing back at inspect_modeline.
    targets =
      for id <- 2..(tuple_size(popup.links) + 1),
          {:modeline, %{segment: seg}} <- [HoverPopup.link_at(popup, id)] do
        {seg.id, seg.target}
      end

    assert {:problem, :lsp_info} in targets
    assert {:problem, :open_config} in targets
    assert {:problem, :parser_restart} in targets
    refute Enum.any?(targets, &match?({:notices, _}, &1))
  end
end
