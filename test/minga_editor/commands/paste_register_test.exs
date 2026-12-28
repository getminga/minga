defmodule MingaEditor.Commands.PasteRegisterTest do
  @moduledoc """
  Regression coverage for register puts through Vim key routing and the live editor.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Events
  alias MingaEditor.CommandStateHelpers
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.Input.Router
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ExtensionSurfaces

  test "counted named paste after uses the selected register for every copy" do
    ctx = start_editor("ALPHA\nBETA\nTARGET\n")

    send_keys_sync(ctx, ~S["ayyjyyj"a2p])

    assert buffer_content(ctx) == "ALPHA\nBETA\nTARGET\nALPHA\nALPHA\n"
  end

  describe "register payloads and placement" do
    setup do
      events = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
      start_supervised!({Events, name: events})
      %{events: events}
    end

    test "counted named paste repeats a multiline payload without interleaving copies", %{
      events: events
    } do
      buffer = paste_buffer("A\nB\nTARGET\n", ~S[gg"ayyj"Ayyj"a2p], events)

      assert Buffer.content(buffer) == "A\nB\nTARGET\nA\nB\nA\nB\n"
    end

    for {prefix, put, expected} <- [
          {~S["ayyj"Ayts], "p", "界first\nβsecond\n界first\nβ\nthird"},
          {~S["aytfj"Add], "p", "界first\nthird\n界\nβsecond"},
          {~S["ayyj"AxG0], "p", "界first\nsecond\nthird\n界first\nβ"},
          {~S["aytfj"Ayts], "p", "界first\nβ界βsecond\nthird"},
          {~S["ayyj"Ayy], "p", "界first\nβsecond\n界first\nβsecond\nthird"},
          {~S["ayyj"Ayy"_dd], "p", "界first\nthird\n界first\nβsecond"},
          {~S["aytfj"Ayy], "P", "界first\n界\nβsecond\nβsecond\nthird"}
        ] do
      test "named and unnamed puts after #{inspect(prefix)} insert the same accumulated text", %{
        events: events
      } do
        for separator <- ["\n", "\r\n"], reg <- ["", ~S["a]] do
          content = String.replace("界first\nβsecond\nthird", "\n", separator)
          buffer = paste_buffer(content, unquote(prefix) <> reg <> unquote(put), events)

          assert Buffer.content(buffer) == String.replace(unquote(expected), "\n", separator)
        end
      end
    end

    test "append deletes and black-hole yanks still leave register zero as the last yank", %{
      events: events
    } do
      buffer = paste_buffer("界first\nβsecond\nthird", ~S["ayyj"Ayts"AxG0"_yy"0p], events)

      assert Buffer.content(buffer) == "界first\nsecond\ntβhird"
    end

    test "counted charwise p and P keep adjacent text together", %{events: events} do
      after_cursor = paste_buffer("X\nabc\n", ~S[gg0"ay$j0"a2p], events)
      before_cursor = paste_buffer("X\nabc\n", ~S[gg0"ay$j0"a2P], events)

      assert Buffer.content(after_cursor) == "X\naXXbc\n"
      assert Buffer.content(before_cursor) == "X\nXXabc\n"
    end

    test "a leading line terminator selects the last character before the inserted break", %{
      events: events
    } do
      for terminator <- ["\n", "\r\n"], keys <- [~S["ap], ~S[l"aP]] do
        payload = terminator <> "β"

        buffer =
          "界bcd"
          |> put_state(events)
          |> Helpers.put_in_register("a", payload, :charwise)
          |> buffer_after_keys(keys)

        assert Buffer.content(buffer) == "界" <> payload <> "bcd"
        assert Buffer.cursor(buffer) == {0, 0}
      end
    end

    test "characterwise puts stay on the same row across CRLF terminators", %{events: events} do
      for {content, keys, expected, cursor} <- [
            {"X\r\n\r\nabc", "xjp", "\r\nX\r\nabc", {1, 0}},
            {"X\r\n\r\nabc", "xjP", "\r\nX\r\nabc", {1, 0}},
            {"X\r\n", "xjp", "\r\nX", {1, 0}},
            {"X\r\n", "xjP", "\r\nX", {1, 0}},
            {"X\r\nab界\r\nnext", "xj$p", "\r\nab界X\r\nnext", {1, 5}}
          ] do
        buffer = paste_buffer(content, keys, events)

        assert Buffer.content(buffer) == expected
        assert Buffer.cursor(buffer) == cursor
      end
    end

    test "counted puts preserve repeated blank line payloads", %{events: events} do
      cases = [
        {~S[gg"ayyj"a2p], "\nTARGET\n\n\nTAIL\n"},
        {~S[ggyyj2p], "\nTARGET\n\n\nTAIL\n"},
        {~S[gg"ayyj"a2P], "\n\n\nTARGET\nTAIL\n"},
        {~S[ggyyj2P], "\n\n\nTARGET\nTAIL\n"}
      ]

      for {keys, expected} <- cases do
        buffer = paste_buffer("\nTARGET\nTAIL\n", keys, events)
        assert Buffer.content(buffer) == expected
      end
    end

    test "counted linewise p and P preserve adjacent blank rows per copy", %{events: events} do
      after_cursor = paste_buffer("FIRST\n\nTARGET\nTAIL\n", ~S[gg"a2yyjj"a2p], events)
      before_cursor = paste_buffer("FIRST\n\nTARGET\nTAIL\n", ~S[gg"a2yyjj"a2P], events)

      assert Buffer.content(after_cursor) == "FIRST\n\nTARGET\nFIRST\n\nFIRST\n\nTAIL\n"
      assert Buffer.content(before_cursor) == "FIRST\n\nFIRST\n\nFIRST\n\nTARGET\nTAIL\n"
    end

    test "counted named paste before uses the selected register for every copy", %{events: events} do
      buffer = paste_buffer("ALPHA\nBETA\nTARGET\n", ~S["ayyjyyj"a2P], events)

      assert Buffer.content(buffer) == "ALPHA\nBETA\nALPHA\nALPHA\nTARGET\n"
    end

    test "counted unnamed paste still repeats the unnamed register", %{events: events} do
      buffer = paste_buffer("ALPHA\nBETA\nTARGET\n", ~S[yyjyyj2p], events)

      assert Buffer.content(buffer) == "ALPHA\nBETA\nTARGET\nBETA\nBETA\n"
    end
  end

  test "count before register selection survives until paste" do
    ctx = start_editor("ALPHA\nBETA\nTARGET\n")

    send_keys_sync(ctx, ~S["ayyjyyj2"ap])

    assert buffer_content(ctx) == "ALPHA\nBETA\nTARGET\nALPHA\nALPHA\n"
  end

  test "a later unrelated command sees the unnamed register after named paste" do
    ctx = start_editor("ALPHA\nBETA\nTARGET\n")

    send_keys_sync(ctx, ~S["ayyjyyj"a2pgg2p])

    assert buffer_content(ctx) ==
             "ALPHA\nBETA\nBETA\nBETA\nTARGET\nALPHA\nALPHA\n"
  end

  test "dot repeats a named linewise put even when the unnamed register is characterwise" do
    ctx = start_editor("ONE\nTWO\nTHREE")
    send_keys_sync(ctx, ~S["ayyj"bywj"ap.])

    assert buffer_content(ctx) == "ONE\nTWO\nTHREE\nONE\nONE"
    assert buffer_cursor(ctx) == {4, 0}
  end

  test "dot overrides the count of a named put regardless of prefix order" do
    for keys <- [~S["ayww"byww"a2p3.], ~S["ayww"byww2"ap3.]] do
      ctx = start_editor("AAA BBB CCC")
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == "AAA BBB CAAA AAA AAA AAA AAA CC"
      assert buffer_cursor(ctx) == {0, 28}
    end
  end

  test "dot repeats a counted named put before the cursor" do
    ctx = start_editor("AAA BBB CCC")
    send_keys_sync(ctx, ~S["ayww"byww"a2P.])

    assert buffer_content(ctx) == "AAA BBB AAA AAAAAA AAA  CCC"
    assert buffer_cursor(ctx) == {0, 22}
  end

  test "dot repeats a multi-digit put count in original order" do
    ctx = start_editor("X\nEND")
    send_keys_sync(ctx, "xj12p.")

    assert buffer_content(ctx) == "\nEXXXXXXXXXXXXXXXXXXXXXXXXND"
    assert buffer_cursor(ctx) == {1, 24}
  end

  test "Escape cancels a selected register before a repeated put" do
    ctx = start_editor("AAA BBB CCC")
    send_keys_sync(ctx, ~S["ayww"byww"a<Esc>2p.])

    assert buffer_content(ctx) == "AAA BBB CBBB BBB BBB BBB CC"
    assert buffer_cursor(ctx) == {0, 24}
  end

  @spec paste_buffer(String.t(), String.t(), Events.registry()) :: pid()
  defp paste_buffer(content, keys, events) do
    content
    |> put_state(events)
    |> buffer_after_keys(keys)
  end

  @spec put_state(String.t(), Events.registry()) :: EditorState.t()
  defp put_state(content, events) do
    buffer = CommandStateHelpers.start_buffer(content, filetype: :text, events_registry: events)
    assert {:ok, 0} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 0)

    state =
      TestHelpers.base_state(
        buffer: buffer,
        rendering: :disabled,
        parser_manager: nil,
        port_manager: nil
      )

    surfaces = ExtensionSurfaces.install_events_registry(state.extension_surfaces, events)
    %{state | extension_surfaces: surfaces}
  end

  @spec buffer_after_keys(EditorState.t(), String.t()) :: pid()
  defp buffer_after_keys(state, keys) do
    state = Enum.reduce(String.to_charlist(keys), state, &Router.route_key(&2, &1, 0))
    state.workspace.buffers.active
  end
end
