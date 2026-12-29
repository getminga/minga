defmodule MingaEditor.Commands.Visual do
  @moduledoc """
  Visual selection commands: delete, yank, and wrap (auto-pair) the current
  visual selection.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Buffer.Document
  alias MingaEditor.Agent.View.PromptProjection
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.Input.ParserQuery
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.VimState
  alias Minga.Mode
  alias Minga.Mode.VisualState

  @type state :: EditorState.t()

  @command_specs [
    {:delete_visual_selection, "Delete visual selection", true},
    {:change_visual_selection, "Change visual selection", true},
    {:yank_visual_selection, "Yank visual selection", true},
    {:select_all, "Select all", true}
  ]

  command(:copy_or_interrupt, "Copy selection or interrupt", requires_buffer: false)

  @spec execute(state(), Mode.command()) :: state()

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{}}}} = state,
        :copy_or_interrupt
      ) do
    execute(state, :yank_visual_selection)
  end

  def execute(state, :copy_or_interrupt) do
    MingaEditor.Input.Interrupt.interrupt(state)
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{} = ms}}} = state,
        command
      )
      when command in [
             :delete_visual_selection,
             :change_visual_selection,
             :cmd_cut,
             :yank_visual_selection
           ] do
    execute(state, command, ms)
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{} = ms}}} = state,
        {:wrap_visual_selection, _open, _close} = command
      ) do
    execute(state, command, ms)
  end

  def execute(
        %{
          workspace: %{buffers: %{active: buf}, editing: %{mode_state: %VisualState{} = ms} = vim}
        } =
          state,
        {:visual_text_object, modifier, :minga_change}
      ) do
    case Buffer.review_text_object(buf, modifier, :select) do
      {:selected, kind, start, snapshot} ->
        type = if kind == :linewise, do: :line, else: :char
        set_object_selection(state, vim, ms, start, type, {buf, snapshot})

      :empty ->
        state
    end
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}, editing: %{mode_state: %VisualState{}}}} = state,
        {:visual_text_object, modifier, {:structural, type}}
      ) do
    origin = ParserQuery.file_origin(state, buf)

    Helpers.query_text_object(state, origin, modifier, type, fn
      state, {first, last} when first <= last ->
        case Buffer.move_to_at_marker(buf, origin.marker, last) do
          :ok ->
            vim = state.workspace.editing
            source = {buf, origin.snapshot}
            {:resume, set_object_selection(state, vim, vim.mode_state, first, :char, source)}

          {:error, :stale} ->
            {:abort, state}
        end

      state, _miss ->
        {:abort, state}
    end)
  end

  def execute(
        %{
          workspace: %{buffers: %{active: buf}, editing: %{mode_state: %VisualState{} = ms} = vim}
        } =
          state,
        {:visual_text_object, modifier, spec}
      ) do
    {gb, {_, version, sequence}} = Buffer.snapshot_with_revision(buf)
    cursor = Document.cursor(gb)

    range =
      Helpers.compute_text_object_range(
        gb,
        cursor,
        modifier,
        spec,
        buf
      )

    case range do
      nil ->
        state

      {start_pos, end_pos} when start_pos > end_pos ->
        state

      {start_pos, end_pos} ->
        case Buffer.move_to_at_marker_with_revision(buf, {version, sequence, cursor}, end_pos) do
          {:ok, snapshot} ->
            type = visual_type_for_text_object(spec)
            set_object_selection(state, vim, ms, start_pos, type, {buf, snapshot})

          {:error, :stale} ->
            state
        end
    end
  end

  # ── Select all ─────────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :select_all) when is_pid(buf) do
    case MingaEditor.Shell.Traditional.InFileReview.defer_reject_input(
           state,
           buf,
           {:command, buf, :select_all}
         ) do
      {:held, state} ->
        state

      :independent ->
        snapshot = Buffer.select_all(buf)
        visual = VisualState.new(:line, {0, 0}, {buf, snapshot})
        workspace = MingaEditor.Session.State.transition_mode(state.workspace, :visual, visual)
        %{state | workspace: workspace}
    end
  end

  @doc "Executes a visual command using an explicit leaving `VisualState`."
  @spec execute(state(), Mode.command(), VisualState.t()) :: state()
  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        command,
        %VisualState{} = ms
      )
      when command in [:delete_visual_selection, :change_visual_selection, :cmd_cut] do
    {kind, register_type} =
      case ms.visual_type do
        :char -> {:characterwise, :charwise}
        :line -> {:linewise, :linewise}
      end

    action = if command == :change_visual_selection, do: :change, else: :delete
    anchor = prepare_selection_anchor(state, buf, kind, ms.visual_anchor)

    case Buffer.cut_selection(buf, kind, anchor, action) do
      {:ok, text} when command == :cmd_cut ->
        state = Helpers.put_register_and_sync(state, text, :delete, register_type)
        %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)}

      {:ok, text} ->
        put_register(state, text, :delete, register_type)

      {:error, :read_only} ->
        state
        |> MingaEditor.Editing.reset_active_register()
        |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish("Buffer is read-only")
    end
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        :yank_visual_selection,
        %VisualState{} = ms
      ) do
    anchor = ms.visual_anchor
    visual_type = ms.visual_type
    cursor = Buffer.cursor(buf)

    {yanked, reg_type, flash_start, flash_end} =
      case visual_type do
        :char ->
          {from, to} = resolve_charwise_selection(state, buf, anchor, cursor)
          {Buffer.text_between_inclusive(buf, from, to), :charwise, from, to}

        :line ->
          {anchor_line, _} = anchor
          {cursor_line, _} = cursor
          start_line = min(anchor_line, cursor_line)
          end_line = max(anchor_line, cursor_line)

          {Buffer.linewise_register_text(buf, start_line, end_line), :linewise, {start_line, 0},
           {end_line, 0}}
      end

    state = put_register(state, yanked, :yank, reg_type)
    Helpers.maybe_start_yank_flash(state, buf, flash_start, flash_end, reg_type)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:wrap_visual_selection, open, close},
        %VisualState{} = ms
      ) do
    kind = if ms.visual_type == :line, do: :linewise, else: :characterwise
    anchor = prepare_selection_anchor(state, buf, kind, ms.visual_anchor)

    case Buffer.wrap_selection(buf, kind, anchor, open, close) do
      :ok ->
        state

      {:error, :read_only} ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")
    end
  end

  @doc """
  Resolves ordered inclusive `{from, to}` bounds for a characterwise selection.

  In the agent composer, widens either endpoint that touches a collapsed paste placeholder.
  """
  @spec resolve_charwise_selection(state(), pid(), Document.position(), Document.position()) ::
          {Document.position(), Document.position()}
  def resolve_charwise_selection(
        %{workspace: %{agent_ui: %{panel: %{prompt_buffer: buf}}}},
        buf,
        anchor,
        cursor
      )
      when is_pid(buf) do
    PromptProjection.buffer_characterwise_selection_bounds(buf, anchor, cursor)
  end

  def resolve_charwise_selection(_state, _buf, anchor, cursor) do
    Helpers.sort_positions(anchor, cursor)
  end

  @doc """
  Aligns the live caret and returns the anchor for a selection edit.

  In the agent composer, widens characterwise edits across any touched collapsed paste placeholder.
  """
  @spec prepare_selection_anchor(
          state(),
          pid(),
          Minga.Buffer.Selection.kind(),
          Document.position()
        ) ::
          Document.position()
  def prepare_selection_anchor(
        %{workspace: %{agent_ui: %{panel: %{prompt_buffer: buf}}}},
        buf,
        :characterwise,
        anchor
      )
      when is_pid(buf) do
    cursor = Buffer.cursor(buf)
    {from, to} = PromptProjection.buffer_characterwise_selection_bounds(buf, anchor, cursor)

    # Move caret to `from` and return `to` as anchor so edits cover the full placeholder and undo lands at `from`.
    if from != cursor, do: Buffer.move_to(buf, from)
    to
  end

  def prepare_selection_anchor(_state, _buf, _kind, anchor), do: anchor

  @spec set_object_selection(
          state(),
          VimState.t(),
          VisualState.t(),
          Document.position(),
          VisualState.selection_type(),
          VisualState.anchor_source()
        ) ::
          state()
  defp set_object_selection(state, vim, mode, anchor, type, source) do
    mode = mode |> VisualState.set_anchor(anchor, source) |> VisualState.set_type(type)

    %{
      state
      | workspace:
          MingaEditor.Session.State.set_editing(
            state.workspace,
            VimState.set_mode_state(vim, mode)
          )
    }
  end

  @spec visual_type_for_text_object(term()) :: :char | :line
  defp visual_type_for_text_object(:paragraph), do: :line
  defp visual_type_for_text_object(_spec), do: :char

  commands(@command_specs)

  # Copies from the agent chat are explicitly system clipboard operations.
  @spec put_register(state(), String.t(), :yank | :delete, MingaEditor.State.Registers.reg_type()) ::
          state()
  defp put_register(state, text, kind, reg_type) do
    if agent_chat_window?(state) do
      Helpers.put_register_and_sync(state, text, kind, reg_type)
    else
      Helpers.put_register(state, text, kind, reg_type)
    end
  end

  # Checks if the active window is an agent chat window by inspecting
  # the window's content field (structural check, no GenServer call).
  defp agent_chat_window?(state) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      %{content: {:agent_chat, _}} -> true
      _ -> false
    end
  end
end
