defmodule Minga.Config.FormatBufferAdviceDocTest do
  # Runs the `advise :around, :format_buffer` example from docs/CONFIGURATION.md
  # through the same advice chain the editor uses, with real editor state.
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Advice
  alias Minga.Config.Options
  alias Minga.Diagnostics
  alias Minga.Events
  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Frontend

  # Copied from the "Command advice" example in docs/CONFIGURATION.md.
  # The only difference from the example is the explicitly supplied diagnostics store.
  defp documented_advice(diagnostics) do
    fn execute, state ->
      errors =
        diagnostics
        |> Diagnostics.for_buffer(EditorAPI.active_buffer(state))
        |> Enum.count(fn d -> d.severity == :error end)

      if errors == 0 do
        execute.(state)
      else
        EditorAPI.notice(state, "Format skipped: #{errors} error(s)")
      end
    end
  end

  setup do
    table = __MODULE__
    registry = Module.concat(__MODULE__, Events)
    start_supervised!({Advice, name: table})
    start_supervised!({Events, name: registry})
    options = start_supervised!({Options, name: nil, events_registry: registry})
    diagnostics = start_supervised!({Diagnostics, name: nil, events_registry: registry})

    test_pid = self()

    execute = fn state ->
      send(test_pid, :format_ran)
      state
    end

    %{
      table: table,
      registry: registry,
      options: options,
      diagnostics: diagnostics,
      execute: execute
    }
  end

  test "documented snippet runs the command for a scratch buffer", ctx do
    state = editor_with_buffer(ctx, content: "scratch text")

    assert wrap_documented_advice(ctx).(state) == state
    assert_received :format_ran
  end

  @tag :tmp_dir
  test "documented snippet runs the command for a file-backed buffer with no diagnostics", ctx do
    path = Path.join(ctx.tmp_dir, "clean.ex")
    File.write!(path, "defmodule Clean do\nend\n")
    state = editor_with_buffer(ctx, file_path: path, allow_missing: false)

    assert Buffer.file_path(EditorAPI.active_buffer(state)) == path
    assert wrap_documented_advice(ctx).(state) == state
    assert_received :format_ran
  end

  test "documented :override snippet replaces format_buffer and reports it", ctx do
    # Copied from the `:override` example in docs/CONFIGURATION.md.
    :ok =
      Advice.register(ctx.table, :override, :format_buffer, fn state ->
        MingaEditor.Extension.EditorAPI.notice(state, "Formatting is off in this project")
      end)

    state = editor_with_buffer(ctx, content: "scratch text")

    assert Advice.wrap(ctx.table, :format_buffer, ctx.execute).(state) ==
             EditorAPI.notice(state, "Formatting is off in this project")

    refute_received :format_ran
  end

  defp wrap_documented_advice(ctx) do
    :ok = Advice.register(ctx.table, :around, :format_buffer, documented_advice(ctx.diagnostics))
    Advice.wrap(ctx.table, :format_buffer, ctx.execute)
  end

  defp editor_with_buffer(ctx, opts) do
    buffer =
      start_supervised!(
        {BufferProcess,
         opts ++
           [
             events_registry: ctx.registry,
             options_server: ctx.options,
             filetype: :elixir,
             swap_dir: nil
           ]}
      )

    %EditorState{
      workspace: %SessionState{buffers: %Buffers{active: buffer, list: [buffer], active_index: 0}},
      frontend: Frontend.new(backend: :headless),
      shell_runtime: Runtime.new(Runtime.default_entry(), %ShellState{})
    }
  end
end
