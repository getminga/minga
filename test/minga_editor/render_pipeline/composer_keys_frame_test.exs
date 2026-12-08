defmodule MingaEditor.RenderPipeline.ComposerKeysFrameTest do
  @moduledoc "The frame carries the composer facts its key hints depend on: whether ↩ sends, and whether the frontend can send ⌃↩ apart from ↩ (#5242)."

  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.TerminalReport
  alias MingaEditor.RenderPipeline.FrameIntent
  alias MingaEditor.State, as: EditorState

  setup do
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))
    %{options: options}
  end

  test "↩ sends by default, and the frame follows the setting", %{options: options} do
    ctx = start_editor("hello", options_server: options)
    assert FrameIntent.from_editor_state(editor_state(ctx)).chat_enter_sends

    Options.set(options, :chat_enter_sends, false)
    refute FrameIntent.from_editor_state(editor_state(ctx)).chat_enter_sends
  end

  test "the macOS app can always send ⌃↩", %{options: options} do
    ctx =
      start_editor("hello",
        options_server: options,
        capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true}
      )

    assert FrameIntent.from_editor_state(editor_state(ctx)).ctrl_enter
  end

  test "a terminal can send ⌃↩ only once it reports the Kitty keyboard protocol", %{
    options: options
  } do
    ctx =
      start_editor("hello",
        options_server: options,
        capabilities: %Capabilities{frontend_type: :tui, semantic_ui: true}
      )

    state = editor_state(ctx)
    refute FrameIntent.from_editor_state(state).ctrl_enter

    for {status, expected} <- [detected: true, missing: false, fallback: false, pending: false] do
      report = TerminalReport.new([{:kitty_keyboard, status, :answered}])
      reported = EditorState.accept_terminal_report(state, report)

      assert FrameIntent.from_editor_state(reported).ctrl_enter == expected,
             "Kitty keyboard #{status} should give ctrl_enter #{expected}"
    end
  end
end
