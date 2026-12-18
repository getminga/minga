defmodule Minga.Bench.GtkEditorSurface.CaptureKeyframe do
  @moduledoc """
  Captures the full-document `gui_window_content` (0x80) keyframe a real Editor sends to a native GUI frontend, for the Rust GTK editor surface benchmark (#5398).

  It starts an Editor against a headless semantic-UI port at 220x60, exactly as `bench/frame_staging_capture.exs` does, opens a file, scrolls until the window is promoted to full-document residence, and writes the largest 0x80 command it saw, framing included (`opcode(1) + payload_len(4) + payload`).

  Documents:

    * `synthetic_50000`: the same 50,000-line generated Elixir file `bench/frame_staging_capture.exs` uses, so the decode time compares directly with the macOS figure in #3913.
    * `source_65000`: 65,000 lines of real Elixir from this repository's `lib/`, concatenated in sorted path order. The BEAM caps full-document residence at 65,536 rows, so this is the largest real-code keyframe it sends; the GTK prototype repeats its rows to reach 100,000.

  Both documents are highlighted by the tree-sitter parser before the keyframe is taken: the script starts the parser pool, waits for the highlight, then resizes the window away and back so the BEAM sends a fresh styled keyframe.

  `--plain` captures only `synthetic_50000` without starting the parser, so its rows carry no highlight spans. That matches how the macOS receipt for #3913 captured its 50,000-line keyframe in the test environment.

  Run with: `MIX_ENV=test mix run bench/gtk_editor_surface/capture_keyframe.exs OUTPUT_DIR [--plain]`
  """

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Test.HeadlessPort
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Frontend.Capabilities

  @width 220
  @height 60
  @warmup_scrolls 20
  @scroll_lines 3
  @window_content 0x80
  @highlight_wait_ms 15_000

  @caps %Capabilities{
    frontend_type: :native_gui,
    float_support: :native,
    image_support: :native,
    semantic_ui: true
  }

  @type document :: :synthetic_50000 | :source_65000

  @spec run([String.t()]) :: :ok
  def run([output_dir]) do
    File.mkdir_p!(output_dir)
    {:ok, _pool} = Minga.Parser.Pool.start_link([])
    Enum.each([:synthetic_50000, :source_65000], &capture(&1, output_dir, :styled))
  end

  def run([output_dir, "--plain"]) do
    File.mkdir_p!(output_dir)
    capture(:synthetic_50000, output_dir, :plain)
  end

  def run(_args),
    do:
      raise(
        "usage: MIX_ENV=test mix run bench/gtk_editor_surface/capture_keyframe.exs OUTPUT_DIR [--plain]"
      )

  @spec capture(document(), String.t(), :styled | :plain) :: :ok
  defp capture(document, output_dir, styling) do
    text = document_text(document)
    lines = text |> String.split("\n") |> length()
    {:ok, recorder} = Agent.start_link(fn -> nil end)
    ctx = start_editor(document, text, recorder)

    try do
      window_id = active_window_id(ctx)
      Enum.each(1..@warmup_scrolls, fn _ -> scroll(ctx, window_id) end)
      if styling == :styled, do: await_highlight(ctx)
      _ = :sys.get_state(ctx.port)
      keyframe = Agent.get(recorder, & &1) || raise "no 0x80 window content was sent"
      name = if styling == :styled, do: "#{document}", else: "#{document}_plain"
      path = Path.join(output_dir, "#{name}.keyframe")
      File.write!(path, keyframe)

      manifest = %{
        document: document,
        styling: styling,
        file_lines: lines,
        file_bytes: byte_size(text),
        keyframe_bytes: byte_size(keyframe),
        viewport: "#{@width}x#{@height}",
        revision: revision()
      }

      File.write!(Path.join(output_dir, "#{name}.json"), JSON.encode!(manifest) <> "\n")
      IO.puts("Wrote #{path} (#{byte_size(keyframe)} bytes, #{lines} lines)")
    after
      Enum.each([ctx.generation, ctx.buffer, ctx.port, ctx.sidebar], &stop/1)
      File.rm(ctx.document_path)
      Agent.stop(recorder)
    end
  end

  # ── Documents ──────────────────────────────────────────────────────────────

  @spec document_text(document()) :: String.t()
  defp document_text(:synthetic_50000) do
    Enum.map_join(1..50_000, "\n", fn index ->
      case rem(index, 5) do
        0 -> "  def function_#{index}(value), do: value + #{index}"
        1 -> "  # comment line #{index} alpha beta gamma delta"
        2 -> "  @spec function_#{index + 3}(integer()) :: integer()"
        3 -> "  defp helper_#{index}(%{key: key}), do: {:ok, key, \"text #{index}\"}"
        4 -> ""
      end
    end)
  end

  defp document_text(:source_65000) do
    Path.join(File.cwd!(), "lib/**/*.ex")
    |> Path.wildcard()
    |> Enum.sort()
    |> Stream.flat_map(fn path -> path |> File.read!() |> String.split("\n") end)
    |> Enum.take(65_000)
    |> Enum.join("\n")
  end

  # ── Recording ──────────────────────────────────────────────────────────────

  # A sys debug hook on the HeadlessPort sees every admission without changing the frontend; it keeps the largest 0x80 command.
  @spec record_event(pid(), term(), term()) :: pid()
  defp record_event(recorder, {:in, {:"$gen_cast", {:send_commands, commands}}}, _name),
    do: record(recorder, commands)

  defp record_event(recorder, {:in, {:"$gen_call", _from, {:send_commands, commands}}}, _name),
    do: record(recorder, commands)

  defp record_event(
         recorder,
         {:in, {:"$gen_call", _from, {:send_render_commands, commands, _sent_at}}},
         _name
       ),
       do: record(recorder, commands)

  defp record_event(recorder, _event, _name), do: recorder

  @spec record(pid(), [iodata()]) :: pid()
  defp record(recorder, commands) do
    largest =
      commands
      |> Enum.map(&IO.iodata_to_binary/1)
      |> Enum.filter(&match?(<<@window_content, _::binary>>, &1))
      |> Enum.max_by(&byte_size/1, fn -> nil end)

    if largest do
      Agent.update(recorder, fn
        nil -> largest
        kept when byte_size(kept) > byte_size(largest) -> kept
        _kept -> largest
      end)
    end

    recorder
  end

  # ── Editor lifecycle ───────────────────────────────────────────────────────

  @spec start_editor(document(), String.t(), pid()) :: map()
  defp start_editor(document, text, recorder) do
    id = System.unique_integer([:positive])
    sidebar_registry = :"minga_gtk_surface_sidebar_#{id}"
    {:ok, sidebar} = Sidebar.start_link(name: sidebar_registry, notify: false)
    {:ok, port} = HeadlessPort.start_link(width: @width, height: @height, capabilities: @caps)
    :ok = :sys.install(port, {&record_event/3, recorder})
    # The buffer loads its path from disk, so the document must exist there.
    path = Path.join(System.tmp_dir!(), "minga_gtk_surface_#{id}_#{document}.ex")
    File.write!(path, text)
    {:ok, buffer} = BufferProcess.start_link(file_path: path)

    {:ok, generation} =
      MingaEditor.GenerationSupervisor.start_editor_generation_link(
        name: :"gtk_surface_editor_#{id}",
        backend: :headless,
        port_manager: port,
        buffer: buffer,
        width: @width,
        height: @height,
        editing_model: :vim,
        sidebar_registry: sidebar_registry,
        suppress_tool_prompts: true
      )

    {:ok, editor} = MingaEditor.GenerationSupervisor.editor_owner(generation)

    ctx = %{
      generation: generation,
      editor: editor,
      buffer: buffer,
      port: port,
      sidebar: sidebar,
      document_path: path
    }

    ref = HeadlessPort.prepare_await(port)
    send(editor, {:minga_input, {:ready, @width, @height, 0, :new_connection}})
    {:ok, _snapshot} = HeadlessPort.collect_frame(ref, 30_000)
    ctx
  end

  @spec active_window_id(map()) :: non_neg_integer()
  defp active_window_id(%{editor: editor}) do
    state = :sys.get_state(editor)
    MingaEditor.Session.State.active_window_struct(state.workspace).id
  end

  @spec scroll(map(), non_neg_integer()) :: :ok
  defp scroll(%{editor: editor, port: port}, window_id) do
    _ = :sys.get_state(editor, 60_000)
    ref = HeadlessPort.prepare_await(port)
    send(editor, {:minga_input, {:scroll_batch, window_id, @scroll_lines, :down}})
    {:ok, _snapshot} = HeadlessPort.collect_frame(ref, 60_000)
    :ok
  end

  # Give the parser time to highlight the whole document, then force a full keyframe with a resize away and back.
  @spec await_highlight(map()) :: :ok
  defp await_highlight(ctx) do
    receive do
    after
      @highlight_wait_ms -> :ok
    end

    resize(ctx, @width, @height + 1)
    resize(ctx, @width, @height)
  end

  @spec resize(map(), pos_integer(), pos_integer()) :: :ok
  defp resize(%{editor: editor, port: port}, width, height) do
    _ = :sys.get_state(editor, 60_000)
    ref = HeadlessPort.prepare_await(port)
    send(editor, {:minga_input, {:resize, width, height}})
    {:ok, _snapshot} = HeadlessPort.collect_frame(ref, 60_000)
    :ok
  end

  @spec revision() :: String.t()
  defp revision do
    case System.cmd("git", ["rev-parse", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _ -> "unknown"
    end
  end

  @spec stop(pid()) :: :ok
  defp stop(pid) when is_pid(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, 1_000)
    :ok
  catch
    :exit, _ -> :ok
  end
end

Minga.Bench.GtkEditorSurface.CaptureKeyframe.run(System.argv())
