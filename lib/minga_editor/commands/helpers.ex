defmodule MingaEditor.Commands.Helpers do
  @moduledoc """
  Shared helper functions used across MingaEditor.Commands sub-modules.

  All functions are public so sub-modules can call them directly. These
  helpers are intentionally not part of the public Commands API — callers
  should use `MingaEditor.Commands.execute/2` instead.
  """

  alias Minga.Buffer
  alias Minga.Buffer.Document
  alias Minga.Buffer.Lines
  alias Minga.Clipboard
  alias Minga.Core.Unicode
  alias Minga.Editing, as: CoreEditing
  alias Minga.Editing.Motion.Char
  alias Minga.Editing.Motion.Line
  alias MingaEditor.Editing
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.State.Registers
  alias MingaEditor.FoldMap
  alias Minga.Mode.State, as: ModeState
  alias MingaEditor.Input.ParserQuery
  alias MingaEditor.Input.Ordered

  require Minga.Editing.Motion.Word, as: Word

  @typedoc "Internal editor state."
  @type state :: EditorState.t()

  @typedoc "Operator kind for register and range operations."
  @type operator_action :: :change | :delete | :yank
  @typep prepared_word ::
           {:word_range, Buffer.document(),
            {:charwise, Buffer.position(), Buffer.position()}
            | {:linewise, non_neg_integer(), non_neg_integer()}}
  @typep char_search ::
           {:char_search, Char.direction(), String.t(), pos_integer(), Char.search_kind()}
  @typep file_jump :: Minga.Buffer.Operation.file_jump_motion()
  @word_actions %{
    delete_motion: :delete,
    delete_motion_counted: :delete,
    change_motion: :change,
    change_motion_counted: :change,
    yank_motion: :yank,
    yank_motion_counted: :yank
  }

  @typedoc "Text object action kind."
  @type text_object_action :: :delete | :yank | :change

  @typedoc "Clipboard sync mode controlling automatic system clipboard integration."
  @type clipboard_mode :: :unnamedplus | :unnamed | :none

  # ── Register helpers ────────────────────────────────────────────────────────

  @doc """
  Writes `text` into the appropriate register(s) based on `reg.active`
  and the operation kind (`:yank` or `:delete`).

  Reads `clipboard_mode` from `state` to decide whether to sync to the
  system clipboard. The 4-arity version lets callers override this
  explicitly (useful in tests to avoid depending on global Options state).
  """
  @spec put_register(state(), String.t(), :yank | :delete, Registers.reg_type()) :: state()
  def put_register(state, text, kind, reg_type \\ :charwise) do
    put_register_with_clipboard(state, text, kind, reg_type, resolve_clipboard(state))
  end

  @doc """
  Like `put_register/4` but with an explicit clipboard mode override.
  Used in tests to avoid depending on global Options state.
  """
  @spec put_register_with_clipboard_override(
          state(),
          String.t(),
          :yank | :delete,
          Registers.reg_type(),
          clipboard_mode()
        ) :: state()
  def put_register_with_clipboard_override(state, text, kind, reg_type, clipboard) do
    put_register_with_clipboard(state, text, kind, reg_type, clipboard)
  end

  @doc "Writes registers and copies once to the system clipboard for an explicit copy action."
  @spec put_register_and_sync(state(), String.t(), :yank | :delete, Registers.reg_type()) ::
          state()
  def put_register_and_sync(state, text, kind, reg_type) do
    if Editing.active_register(state) == "+" do
      put_register_with_clipboard(state, text, kind, reg_type, :none)
    else
      state
      |> put_register_with_clipboard(text, kind, reg_type, :none)
      |> force_clipboard_sync(text)
    end
  end

  @spec put_register_with_clipboard(
          state(),
          String.t(),
          :yank | :delete,
          Registers.reg_type(),
          clipboard_mode()
        ) :: state()
  defp put_register_with_clipboard(state, text, kind, reg_type, clipboard) do
    name = Editing.active_register(state)

    case name do
      "_" ->
        reset_active_register(state)

      "+" ->
        Clipboard.write_async(clipboard_text(state, text), state.interaction.clipboard_server)

        state
        |> write_unnamed(text, reg_type)
        |> maybe_write_yank(text, kind, reg_type)
        |> reset_active_register()

      name when name >= "A" and name <= "Z" ->
        {state, {appended, _appended_type}} =
          Editing.append_named_register(state, String.downcase(name), {text, reg_type})

        state
        |> maybe_write_yank(text, kind, reg_type)
        |> maybe_sync_clipboard(appended, clipboard)
        |> reset_active_register()

      name when name >= "a" and name <= "z" ->
        state
        |> put_in_register(name, text, reg_type)
        |> write_unnamed(text, reg_type)
        |> maybe_write_yank(text, kind, reg_type)
        |> maybe_sync_clipboard(text, clipboard)
        |> reset_active_register()

      _ ->
        effective_name = if name == "", do: "", else: name

        state
        |> put_in_register(effective_name, text, reg_type)
        |> maybe_write_yank(text, kind, reg_type)
        |> maybe_sync_clipboard(text, clipboard)
        |> reset_active_register()
    end
  end

  @doc """
  Reads from the active register, falling back to the unnamed register.

  When `clipboard: :unnamedplus` is set and the active register is unnamed
  (no explicit `"x` prefix), the system clipboard is read and preferred
  if it contains content that differs from the stored unnamed register
  (indicating the user copied something in another app).

  Reads `clipboard_mode` from `state` by default. The 2-arity version
  lets callers override this explicitly for testing.
  """
  @spec get_register(state()) :: {String.t() | nil, Registers.reg_type(), state()}
  def get_register(state) do
    get_register(state, resolve_clipboard(state))
  end

  @spec get_register(state(), clipboard_mode()) ::
          {String.t() | nil, Registers.reg_type(), state()}
  def get_register(state, clipboard) do
    name = Editing.active_register(state)

    if name == "+" do
      text = Clipboard.read(state.interaction.clipboard_server)
      {text, :charwise, reset_active_register(state)}
    else
      reg = Editing.registers(state)
      key = if name == "", do: "", else: name
      entry = Registers.get(reg, key)

      {text, reg_type} =
        case entry do
          {t, ty} -> {t, ty}
          nil -> {nil, :charwise}
        end

      {final_text, final_type} =
        maybe_read_clipboard(
          key,
          {text, text && clipboard_text(state, text)},
          reg_type,
          clipboard,
          state.interaction.clipboard_server
        )

      {final_text, final_type, reset_active_register(state)}
    end
  end

  # When pasting from the unnamed register with clipboard sync enabled,
  # check the system clipboard. If its content differs from what we stored,
  # the user copied something externally, so prefer the clipboard content.
  # Clipboard reads are always :charwise since we have no type metadata.
  # `stored` pairs the register text with what it puts on the clipboard; they differ
  # when the text holds an image marker, which the clipboard gets as its label.
  @spec maybe_read_clipboard(
          String.t(),
          {String.t() | nil, String.t() | nil},
          Registers.reg_type(),
          clipboard_mode(),
          GenServer.server()
        ) :: {String.t() | nil, Registers.reg_type()}
  defp maybe_read_clipboard("", stored, reg_type, clipboard, server) do
    if clipboard in [:unnamedplus, :unnamed] do
      read_clipboard_or_fallback(stored, reg_type, server)
    else
      {elem(stored, 0), reg_type}
    end
  end

  defp maybe_read_clipboard(_key, {stored, _copied}, reg_type, _clipboard, _server),
    do: {stored, reg_type}

  @spec read_clipboard_or_fallback(
          {String.t() | nil, String.t() | nil},
          Registers.reg_type(),
          GenServer.server()
        ) :: {String.t() | nil, Registers.reg_type()}
  defp read_clipboard_or_fallback({stored, copied}, reg_type, server) do
    case Clipboard.read(server) do
      nil -> {stored, reg_type}
      "" -> {stored, reg_type}
      clipboard_text when clipboard_text not in [stored, copied] -> {clipboard_text, :charwise}
      _same -> {stored, reg_type}
    end
  end

  @spec put_in_register(state(), String.t(), String.t(), Registers.reg_type()) :: state()
  def put_in_register(state, name, text, reg_type \\ :charwise) do
    Editing.put_register(state, name, text, reg_type)
  end

  @spec write_unnamed(state(), String.t(), Registers.reg_type()) :: state()
  def write_unnamed(state, text, reg_type \\ :charwise),
    do: put_in_register(state, "", text, reg_type)

  @spec maybe_write_yank(state(), String.t(), :yank | :delete, Registers.reg_type()) :: state()
  def maybe_write_yank(state, text, :yank, reg_type),
    do: put_in_register(state, "0", text, reg_type)

  def maybe_write_yank(state, _text, :delete, _reg_type), do: state

  @doc """
  Syncs text to the system clipboard when the `clipboard` option is set
  to `:unnamedplus` or `:unnamed`. Called automatically by `put_register/4`
  for all register writes except `"_"` (black hole) and `"+"` (explicit
  clipboard, which already writes directly).

  The `clipboard` parameter is passed through from `put_register/4` so
  the decision is made once at the top of the call chain.
  """
  @spec maybe_sync_clipboard(state(), String.t(), clipboard_mode()) :: state()
  def maybe_sync_clipboard(state, text, clipboard) when clipboard in [:unnamedplus, :unnamed] do
    force_clipboard_sync(state, text)
  end

  def maybe_sync_clipboard(state, _text, _clipboard), do: state

  @doc """
  Unconditionally syncs text to the system clipboard, regardless of the
  user's `clipboard` config setting. Used by Cmd+C/X menu actions which
  are explicitly system clipboard operations.
  """
  @spec force_clipboard_sync(state(), String.t()) :: state()
  def force_clipboard_sync(state, text) do
    Clipboard.write_async(clipboard_text(state, text), state.interaction.clipboard_server)

    state
  end

  # The system clipboard gets an image marker's label or a file mention's `@path`,
  # never its private-use marker character. The register keeps the marker, so a
  # put in the composer brings the pill back.
  @spec clipboard_text(state(), String.t()) :: String.t()
  defp clipboard_text(
         %{
           workspace: %{
             agent_ui: %{panel: %{draft_images: images, draft_file_mentions: mentions}}
           }
         },
         text
       ) do
    text =
      if MingaAgent.DraftImages.markers?(text),
        do: MingaAgent.DraftImages.labelled(images, text),
        else: text

    MingaAgent.DraftFileMentions.expand(mentions, text)
  end

  defp clipboard_text(_state, text) do
    text |> MingaAgent.DraftImages.strip() |> MingaAgent.DraftFileMentions.strip()
  end

  @spec reset_active_register(state()) :: state()
  def reset_active_register(state),
    do: Editing.reset_active_register(state)

  # Reads clipboard mode from the active buffer's options. Falls back to
  # :none if no buffer is active (safe default: no clipboard calls).
  @spec resolve_clipboard(state()) :: clipboard_mode()
  defp resolve_clipboard(%{workspace: %{buffers: %{active: buf}}}) when is_pid(buf) do
    Buffer.get_option(buf, :clipboard)
  catch
    :exit, _ -> :none
  end

  defp resolve_clipboard(_state), do: :none

  # ── Yank flash ─────────────────────────────────────────────────────────────

  alias Minga.Config
  alias MingaEditor.Shell.Traditional.FlashesWorkflow
  alias MingaEditor.Shell.Traditional.YankFlash

  @doc """
  Starts a yank flash highlight on the yanked region if the feature is enabled.

  When active, cancels any existing yank flash, adds a highlight decoration
  to the buffer, and schedules the first timer step. No-op in headless mode
  or when the `:yank_flash` config option is false.
  """
  @spec maybe_start_yank_flash(
          state(),
          pid(),
          Buffer.position(),
          Buffer.position(),
          YankFlash.range_type()
        ) :: state()
  def maybe_start_yank_flash(state, buf, start_pos, end_pos, range_type) do
    if state.frontend.backend != :headless and Config.get(:yank_flash) do
      do_start_yank_flash(state, buf, start_pos, end_pos, range_type)
    else
      state
    end
  end

  @spec do_start_yank_flash(
          state(),
          pid(),
          Buffer.position(),
          Buffer.position(),
          YankFlash.range_type()
        ) :: state()
  defp do_start_yank_flash(state, buf, start_pos, end_pos, range_type),
    do: FlashesWorkflow.replace_yank(state, buf, start_pos, end_pos, range_type)

  # ── Positional helpers ──────────────────────────────────────────────────────

  @doc "Returns the two positions sorted so the lesser comes first."
  @spec sort_positions(Buffer.position(), Buffer.position()) ::
          {Buffer.position(), Buffer.position()}
  def sort_positions({l1, c1} = p1, {l2, c2} = p2) do
    if {l1, c1} <= {l2, c2}, do: {p1, p2}, else: {p2, p1}
  end

  @doc "Saves the jump position when the cursor crosses a line boundary."
  @spec save_jump_pos(state(), Buffer.position(), Buffer.position()) :: state()
  def save_jump_pos(state, {from_line, _} = from_pos, {to_line, _})
      when from_line != to_line do
    Editing.save_jump_pos(state, from_pos)
  end

  def save_jump_pos(state, _from_pos, _to_pos), do: state

  # ── Motion application ──────────────────────────────────────────────────────

  @doc "Applies a motion function to the buffer cursor, reporting an explicit miss."
  @spec apply_motion(pid(), Buffer.motion_fun()) :: :ok | :no_motion
  def apply_motion(buf, motion_fn) do
    Buffer.apply_motion(buf, motion_fn)
  end

  @doc "Resolves a motion atom to a new position in the buffer."
  @spec resolve_motion(Buffer.document(), Buffer.position(), atom()) :: Buffer.position()
  def resolve_motion(buf, cursor, :word_forward), do: CoreEditing.word_forward(buf, cursor)
  def resolve_motion(buf, cursor, :word_backward), do: CoreEditing.word_backward(buf, cursor)
  def resolve_motion(buf, cursor, :word_end), do: CoreEditing.word_end(buf, cursor)
  def resolve_motion(buf, cursor, :line_start), do: CoreEditing.line_start(buf, cursor)
  def resolve_motion(buf, cursor, :line_end), do: CoreEditing.line_end(buf, cursor)
  def resolve_motion(buf, _cursor, :document_start), do: CoreEditing.document_start(buf)
  def resolve_motion(buf, _cursor, :document_end), do: CoreEditing.document_end(buf)
  def resolve_motion(buf, cursor, :first_non_blank), do: CoreEditing.first_non_blank(buf, cursor)

  def resolve_motion(buf, cursor, :word_forward_big),
    do: CoreEditing.word_forward_big(buf, cursor)

  def resolve_motion(buf, cursor, :word_backward_big),
    do: CoreEditing.word_backward_big(buf, cursor)

  def resolve_motion(buf, cursor, :word_end_big), do: CoreEditing.word_end_big(buf, cursor)

  def resolve_motion(buf, cursor, :paragraph_forward),
    do: CoreEditing.paragraph_forward(buf, cursor)

  def resolve_motion(buf, cursor, :paragraph_backward),
    do: CoreEditing.paragraph_backward(buf, cursor)

  def resolve_motion(_buf, cursor, _unknown), do: cursor

  @doc "Applies a counted find-char or repeat motion, reporting a missed search."
  @spec apply_find_char(
          pid(),
          ModeState.find_direction(),
          String.t(),
          pos_integer(),
          :initial | :repeat
        ) ::
          :ok | :no_motion
  def apply_find_char(buf, dir, char, count, kind) do
    Buffer.apply_motion(buf, fn doc, cursor ->
      CoreEditing.find_char(doc, cursor, dir, char, count, kind)
    end)
  end

  @doc "Reverses a find-char direction (`f`↔`F`, `t`↔`T`)."
  @spec reverse_find_direction(ModeState.find_direction()) :: ModeState.find_direction()
  def reverse_find_direction(:f), do: :F
  def reverse_find_direction(:F), do: :f
  def reverse_find_direction(:t), do: :T
  def reverse_find_direction(:T), do: :t

  # ── Operator helpers ────────────────────────────────────────────────────────

  @doc "Prepares operator motions and resolves character repeat history before admission."
  @spec prepare_operator_command(pid(), state(), Minga.Mode.command()) ::
          {:no_motion | Minga.Mode.command(), state()}
  def prepare_operator_command(
        _buf,
        state,
        {_, {:char_search, dir, char, _, :initial}} = command
      ) do
    state = Editing.remember_find_char(state, dir, char)
    {command, state}
  end

  def prepare_operator_command(_buf, state, {name, {:char_search_repeat, repeat, count}}) do
    case state.workspace.editing.last_find_char do
      nil ->
        {:no_motion, state}

      {dir, char} ->
        dir = if repeat == :reverse, do: reverse_find_direction(dir), else: dir
        search = {:char_search, dir, char, count, :repeat}
        {{name, search}, state}
    end
  end

  def prepare_operator_command(buf, state, cmd)
      when is_tuple(cmd) and tuple_size(cmd) in [2, 3] and is_map_key(@word_actions, elem(cmd, 0)) and
             Word.is_word_motion(elem(cmd, 1)) do
    action = Map.fetch!(@word_actions, elem(cmd, 0))
    count = if tuple_size(cmd) == 3, do: elem(cmd, 2), else: 1

    case prepare_word(buf, elem(cmd, 1), count, action) do
      :no_motion ->
        {:no_motion, state}

      prepared ->
        # Before/around advice can move the cursor or select a different buffer. In that case resolve at execution.
        cmd =
          if Minga.Config.Advice.advised?(state.interaction.advice_table, elem(cmd, 0)),
            do: cmd,
            else: put_elem(cmd, 1, prepared)

        {cmd, state}
    end
  end

  def prepare_operator_command(_buf, state, cmd), do: {cmd, state}

  @spec prepare_word(pid(), atom(), pos_integer(), operator_action()) ::
          :no_motion | prepared_word()
  defp prepare_word(buf, motion, count, action) do
    doc = Buffer.snapshot(buf)

    case Word.operator_range(doc, Document.cursor(doc), action, motion, count) do
      :no_motion -> :no_motion
      range -> {:word_range, doc, range}
    end
  end

  @doc "Applies a delete, change, or yank operator over a motion range."
  @spec apply_operator_motion(
          pid(),
          state(),
          atom() | prepared_word() | char_search() | file_jump(),
          operator_action()
        ) ::
          state()
  def apply_operator_motion(buf, state, motion, action) when Word.is_word_motion(motion),
    do: apply_word(buf, state, prepare_word(buf, motion, 1, action), action)

  def apply_operator_motion(buf, state, {:word_range, _, _} = prepared, action),
    do: apply_word(buf, state, prepared, action)

  def apply_operator_motion(buf, state, {:char_search, _, _, _, _} = search, action) do
    committed_operator_state(buf, state, search, action)
  end

  def apply_operator_motion(buf, state, :line_end, action) do
    gb = Buffer.snapshot(buf)
    {line, _col} = cursor = Document.cursor(gb)

    case Line.last_content_character(gb, line) do
      {_, _} = target when cursor <= target ->
        apply_operator_range(buf, gb, state, cursor, target, action, false)

      _ ->
        state
    end
  end

  def apply_operator_motion(buf, state, motion, action)
      when motion in [:document_start, :document_end, :line_start, :first_non_blank] do
    committed_operator_state(buf, state, motion, action)
  end

  def apply_operator_motion(buf, state, {:goto_line, _} = motion, action) do
    committed_operator_state(buf, state, motion, action)
  end

  def apply_operator_motion(buf, state, :match_bracket, action),
    do: apply_match_operator(buf, state, 1, action)

  def apply_operator_motion(buf, state, motion, action) do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)
    {first, last} = sort_positions(cursor, resolve_motion(gb, cursor, motion))
    apply_operator_range(buf, gb, state, first, last, action, false)
  end

  @doc "Applies a counted operator over one range."
  @spec apply_operator_motion_counted(
          pid(),
          state(),
          atom() | prepared_word(),
          pos_integer(),
          operator_action()
        ) :: state()
  def apply_operator_motion_counted(buf, state, :match_bracket, _count, :yank),
    do: apply_match_operator(buf, state, 1, :yank)

  def apply_operator_motion_counted(buf, state, :match_bracket, count, action) when count > 1,
    do: apply_match_operator(buf, state, count, action)

  def apply_operator_motion_counted(buf, state, :line_end, count, action) when count > 1 do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)
    {line, col} = cursor
    last_line = Document.line_count(gb) - 1

    if line == last_line do
      state
    else
      if action == :delete and linewise_delete_start?(gb, cursor) do
        {^line, end_line} = Lines.counted_range(gb, count)
        apply_counted_linewise(buf, state, line, col, end_line, action)
      else
        end_line = min(line + count - 1, last_line)
        target = counted_line_end_target(gb, end_line)
        {start_pos, end_pos} = sort_positions(cursor, target)
        apply_operator_range(buf, gb, state, start_pos, end_pos, action, action == :delete)
      end
    end
  end

  def apply_operator_motion_counted(buf, state, motion, count, action)
      when Word.is_word_motion(motion) and count > 1,
      do: apply_word(buf, state, prepare_word(buf, motion, count, action), action)

  def apply_operator_motion_counted(buf, state, {:word_range, _, _} = prepared, count, action)
      when count > 1,
      do: apply_word(buf, state, prepared, action)

  @spec apply_word(pid(), state(), :no_motion | prepared_word(), operator_action()) :: state()
  defp apply_word(_buf, state, :no_motion, _action), do: state

  defp apply_word(
         buf,
         state,
         {:word_range, doc, {:charwise, {line, 0} = pos, {line, 0}}},
         :change
       ) do
    if Document.line_at(doc, line) == "",
      do: reset_active_register(state),
      else: apply_operator_range(buf, doc, state, pos, pos, :change, false)
  end

  defp apply_word(buf, state, {:word_range, doc, {:charwise, first, last}}, action),
    do: apply_operator_range(buf, doc, state, first, last, action, action == :delete)

  defp apply_word(buf, state, {:word_range, _doc, {:linewise, first, last}}, action),
    do: apply_counted_linewise(buf, state, first, 0, last, action)

  @doc "Applies an operator atomically and publishes register text only from its committed range."
  @spec apply_committed_operator(
          pid(),
          state(),
          char_search() | file_jump() | Line.origin_motion() | {:around_word, pos_integer()},
          operator_action()
        ) ::
          {:ok, state()} | {:error, state()}
  def apply_committed_operator(buf, state, {:char_search, dir, char, count, kind}, action) do
    result = Buffer.apply_char_operator(buf, dir, char, count, kind, action)
    publish_operator_result(buf, state, result, action, :charwise)
  end

  def apply_committed_operator(buf, state, motion, action)
      when motion in [:line_start, :first_non_blank] do
    result = Buffer.apply_line_origin_operator(buf, motion, action)
    publish_operator_result(buf, state, result, action, :charwise)
  end

  def apply_committed_operator(buf, state, {:around_word, count}, action) do
    oracle = Capabilities.width_oracle(state.frontend.capabilities)

    case Buffer.apply_around_word_operator(buf, count, action, oracle) do
      {:ok, type, text, first, last} ->
        publish_operator_result(buf, state, {:ok, text, first, last}, action, type)

      failure ->
        publish_operator_result(buf, state, failure, action, :charwise)
    end
  end

  def apply_committed_operator(buf, state, motion, action) do
    oracle = Capabilities.width_oracle(state.frontend.capabilities)
    result = Buffer.apply_file_jump_operator(buf, motion, action, oracle)
    publish_operator_result(buf, state, result, action, :linewise)
  end

  @spec publish_operator_result(
          pid(),
          state(),
          Buffer.Process.char_operator_result() | Buffer.Process.file_jump_operator_result(),
          operator_action(),
          Registers.reg_type()
        ) :: {:ok, state()} | {:error, state()}
  defp publish_operator_result(buf, state, result, action, type) do
    case result do
      :no_motion ->
        {:error, state}

      {:error, :read_only} ->
        {:error,
         MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")}

      {:ok, :empty} when action == :yank ->
        {:ok, put_register(state, "", :yank)}

      {:ok, :empty} ->
        {:ok, Editing.reset_active_register(state)}

      {:ok, text, first, last} when action == :yank ->
        state = put_register(state, text, :yank, type)
        {:ok, maybe_start_yank_flash(state, buf, first, last, type)}

      {:ok, text, _first, _last} ->
        {:ok, put_register(state, text, :delete, type)}
    end
  end

  @spec committed_operator_state(
          pid(),
          state(),
          char_search() | file_jump() | Line.origin_motion() | {:around_word, pos_integer()},
          operator_action()
        ) ::
          state()
  defp committed_operator_state(buf, state, motion, action) do
    case apply_committed_operator(buf, state, motion, action) do
      {:ok, state} -> state
      {:error, state} -> reset_active_register(state)
    end
  end

  @spec counted_line_end_target(Buffer.document(), pos_integer()) ::
          CoreEditing.Motion.position()
  defp counted_line_end_target(gb, end_line) do
    Line.last_content_character(gb, end_line) ||
      {end_line - 1, Lines.content_length(gb, end_line - 1)}
  end

  @spec apply_counted_linewise(
          pid(),
          state(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          operator_action()
        ) :: state()
  defp apply_counted_linewise(buf, state, start_line, start_col, end_line, action) do
    case action do
      :delete ->
        text = Buffer.linewise_register_text(buf, start_line, end_line)
        Buffer.delete_lines(buf, start_line, end_line)
        {line, _} = Buffer.cursor(buf)
        normalize_counted_delete_cursor(buf, {line, start_col})
        put_register(state, text, :delete, :linewise)

      :change ->
        {:ok, text} = Buffer.change_lines(buf, start_line, end_line)
        put_register(state, text, :delete, :linewise)

      :yank ->
        text = Buffer.linewise_register_text(buf, start_line, end_line)
        state = put_register(state, text, :yank, :linewise)
        maybe_start_yank_flash(state, buf, {start_line, 0}, {end_line, 0}, :linewise)
    end
  end

  @spec apply_operator_range(
          pid(),
          Buffer.document(),
          state(),
          CoreEditing.Motion.position(),
          CoreEditing.Motion.position(),
          operator_action(),
          boolean()
        ) :: state()
  defp apply_operator_range(buf, gb, state, start_pos, end_pos, action, normalize_cursor?) do
    text = Document.content_between_inclusive(gb, start_pos, end_pos)

    case action do
      action when action in [:change, :delete] ->
        Buffer.delete_range(buf, start_pos, end_pos)
        state = put_register(state, text, :delete)

        if normalize_cursor? do
          normalize_counted_delete_cursor(buf, start_pos)
        end

        state

      :yank ->
        state = put_register(state, text, :yank)
        maybe_start_yank_flash(state, buf, start_pos, end_pos, :charwise)
    end
  end

  @spec normalize_counted_delete_cursor(pid(), CoreEditing.Motion.position()) :: :ok
  defp normalize_counted_delete_cursor(buf, {line, col}) do
    {_, end_col} = CoreEditing.line_end(Buffer.snapshot(buf), {line, 0})
    Buffer.move_to(buf, {line, min(col, end_col)})
  end

  @spec linewise_delete_start?(Buffer.document(), CoreEditing.Motion.position()) :: boolean()
  defp linewise_delete_start?(gb, {line, col}) do
    text = Document.line_at(gb, line) || ""
    prefix = binary_part(text, 0, min(col, byte_size(text)))
    {_, first_non_blank_col} = CoreEditing.first_non_blank(gb, {line, 0})

    col <= first_non_blank_col or Enum.all?(String.to_charlist(prefix), &(&1 in [?\s, ?\t]))
  end

  @typep matched_range :: {Buffer.position(), Buffer.position()}
  @typep apply_match_range :: (state(), matched_range() -> {Ordered.outcome(), state()})

  @spec apply_match_operator(pid(), state(), pos_integer(), operator_action()) :: state()
  defp apply_match_operator(buf, state, count, action) do
    origin = ParserQuery.origin(state, buf)

    query_match_ranges(state, origin, count, fn state, {first, last} ->
      apply_parser_object(state, origin, {:charwise, first, last}, action)
    end)
  end

  @doc "Looks up one match on the source tree without moving the original caret."
  @spec query_match_range(state(), ParserQuery.origin(), apply_match_range()) :: state()
  def query_match_range(state, origin, apply), do: query_match_ranges(state, origin, 1, apply)

  @spec query_match_ranges(state(), ParserQuery.origin(), pos_integer(), apply_match_range()) ::
          state()
  defp query_match_ranges(state, %{marker: {_, _, cursor}} = origin, count, apply) do
    {_, state} = collect_matches(state, origin, cursor, count, nil, apply)
    state
  end

  @spec collect_matches(
          state(),
          ParserQuery.origin(),
          Buffer.position(),
          pos_integer(),
          matched_range() | nil,
          apply_match_range()
        ) :: {Ordered.outcome(), state()}
  defp collect_matches(state, origin, cursor, count, seen, apply) do
    ParserQuery.step(state, origin, {:match_item, cursor}, fn
      state, {:ok, {_, _} = target} ->
        if covered_match?(target, seen) do
          {:abort, reset_active_register(state)}
        else
          collect_match(state, origin, sort_positions(cursor, target), count, seen, apply)
        end

      state, _miss ->
        {:abort, reset_active_register(state)}
    end)
  end

  @spec covered_match?(Buffer.position(), matched_range() | nil) :: boolean()
  defp covered_match?(_target, nil), do: false
  defp covered_match?(target, {first, last}), do: first <= target and target <= last

  @spec collect_match(
          state(),
          ParserQuery.origin(),
          matched_range(),
          pos_integer(),
          matched_range() | nil,
          apply_match_range()
        ) :: {Ordered.outcome(), state()}
  defp collect_match(state, origin, {first, {row, col}}, count, seen, apply) do
    line = List.first(Buffer.lines(origin.buffer, row, 1), "")
    last_col = match_item_operator_col(line, col)
    last = {row, last_col}
    range = extend_match_range(seen, first, last)

    if count == 1 do
      apply.(state, range)
    else
      # The next repetition starts at the first byte that would survive the
      # preceding deletion. Keep that byte in the original parser snapshot.
      next = {row, Minga.Buffer.Position.after_character_at(line, last_col)}
      collect_matches(state, origin, next, count - 1, range, apply)
    end
  end

  @spec extend_match_range(matched_range() | nil, Buffer.position(), Buffer.position()) ::
          matched_range()
  defp extend_match_range(nil, first, last), do: {first, last}

  defp extend_match_range({start, finish}, first, last),
    do: {min(start, first), max(finish, last)}

  @spec match_item_operator_col(String.t(), non_neg_integer()) :: non_neg_integer()
  defp match_item_operator_col(line_text, col) when col >= byte_size(line_text), do: col

  defp match_item_operator_col(line_text, col) do
    if match_item_token_byte?(:binary.at(line_text, col)) do
      match_item_token_end_col(line_text, col + 1)
    else
      col
    end
  end

  @spec match_item_token_end_col(String.t(), non_neg_integer()) :: non_neg_integer()
  defp match_item_token_end_col(line_text, col) when col >= byte_size(line_text),
    do: byte_size(line_text) - 1

  defp match_item_token_end_col(line_text, col) do
    if match_item_token_byte?(:binary.at(line_text, col)) do
      match_item_token_end_col(line_text, col + 1)
    else
      col - 1
    end
  end

  @spec match_item_token_byte?(byte()) :: boolean()
  defp match_item_token_byte?(byte) do
    byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in [?_, ?-, ?:]
  end

  @doc "Applies a text-object operator, distinguishing a missing target from a matched empty pair."
  @spec apply_text_object(state(), atom(), term(), text_object_action()) ::
          {:ok, state()} | {:error, state()}
  def apply_text_object(
        %{workspace: %{buffers: %{active: buf}}} = state,
        modifier,
        :minga_change,
        action
      ) do
    publish_text_object(buf, state, Buffer.review_text_object(buf, modifier, action), action)
  end

  def apply_text_object(%{workspace: %{buffers: %{active: buf}}} = state, :around, :word, action) do
    apply_committed_operator(buf, state, {:around_word, 1}, action)
  end

  def apply_text_object(
        %{workspace: %{buffers: %{active: buf}}} = state,
        :around,
        {:word, count},
        action
      ) do
    apply_committed_operator(buf, state, {:around_word, count}, action)
  end

  def apply_text_object(%{workspace: %{buffers: %{active: buf}}} = state, modifier, spec, action) do
    snapshot = Buffer.file_sync_revision(buf)
    doc = Buffer.snapshot(buf)
    cursor = Document.cursor(doc)

    case compute_text_object_range(doc, cursor, modifier, spec, buf) do
      nil ->
        {:error, state}

      {first, last} ->
        commit_resolved_text_object(buf, state, snapshot, spec, first, last, action)
    end
  end

  @typep apply_object :: (state(), CoreEditing.TextObject.range() -> {Ordered.outcome(), state()})

  @doc "Acquires a structural text object without blocking the Editor."
  @spec query_text_object(state(), ParserQuery.origin(), :inner | :around, atom(), apply_object()) ::
          state()
  def query_text_object(state, %{marker: {_, _, cursor}} = origin, modifier, type, apply) do
    suffix = if modifier == :inner, do: ".inside", else: ".around"

    ParserQuery.ask(state, origin, {:textobject, cursor, Atom.to_string(type) <> suffix}, fn
      state, {:ok, tree_data} ->
        range =
          if modifier == :inner,
            do: CoreEditing.select_structural_inner(tree_data),
            else: CoreEditing.select_structural_around(tree_data)

        apply.(state, range)

      state, {:error, _} ->
        apply.(state, nil)
    end)
  end

  @doc "Resolves and applies one structural operator at the source caret and sequence."
  @spec apply_structural_object(state(), pid(), :inner | :around, atom(), text_object_action()) ::
          state()
  def apply_structural_object(state, buffer, modifier, type, action) do
    origin = ParserQuery.origin(state, buffer)

    query_text_object(state, origin, modifier, type, fn
      state, {first, last} ->
        apply_parser_object(state, origin, {:charwise, first, last}, action)

      state, nil ->
        {:abort, reset_active_register(state)}
    end)
  end

  @spec apply_parser_object(
          state(),
          ParserQuery.origin(),
          Buffer.Process.resolved_object(),
          text_object_action()
        ) :: {MingaEditor.Input.Ordered.outcome(), state()}
  defp apply_parser_object(state, %{buffer: buf, marker: marker}, object, action) do
    case publish_text_object(
           buf,
           state,
           Buffer.apply_text_object_at_marker(buf, marker, action, object),
           action
         ) do
      {:ok, state} -> {:resume, state}
      {:error, state} -> {:abort, reset_active_register(state)}
    end
  end

  @doc "Atomically commits a resolved text-object range at its exact file snapshot identity."
  @spec commit_resolved_text_object(
          pid(),
          state(),
          Minga.Buffer.TextSnapshot.identity(),
          term(),
          Buffer.position(),
          Buffer.position(),
          text_object_action()
        ) :: {:ok, state()} | {:error, state()}
  def commit_resolved_text_object(buf, state, snapshot, spec, first, last, action) do
    object = resolved_text_object(spec, first, last)
    receipt = Buffer.apply_text_object_at_snapshot(buf, snapshot, action, object)
    publish_text_object(buf, state, receipt, action)
  end

  @spec resolved_text_object(term(), Buffer.position(), Buffer.position()) ::
          Buffer.Process.resolved_object()
  defp resolved_text_object(:paragraph, {a, _}, {b, _}),
    do: {:linewise, {min(a, b), 0}, {max(a, b), 0}}

  defp resolved_text_object(_spec, first, last), do: {:charwise, first, last}

  @spec publish_text_object(
          pid(),
          state(),
          Buffer.Process.review_object_result(),
          text_object_action()
        ) ::
          {:ok, state()} | {:error, state()}
  defp publish_text_object(_buf, state, {:error, :read_only}, _action),
    do:
      {:error, MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")}

  defp publish_text_object(_buf, state, miss, _action) when miss in [:empty, {:error, :stale}],
    do: {:error, state}

  defp publish_text_object(_buf, state, :matched_empty, :yank),
    do: {:ok, put_register(state, "", :yank)}

  defp publish_text_object(_buf, state, :matched_empty, _edit),
    do: {:ok, reset_active_register(state)}

  defp publish_text_object(buf, state, {:operated, kind, text, {first, last}}, :yank) do
    state = put_register(state, text, :yank, kind)
    {:ok, maybe_start_yank_flash(state, buf, first, last, kind)}
  end

  defp publish_text_object(_buf, state, {:operated, kind, text, _range}, _edit),
    do: {:ok, put_register(state, text, :delete, kind)}

  @doc "Computes the range for a text object modifier + spec pair."
  @spec compute_text_object_range(
          Buffer.document(),
          CoreEditing.TextObject.position(),
          atom(),
          term(),
          pid()
        ) :: CoreEditing.TextObject.range()

  def compute_text_object_range(buf, pos, :inner, :word, _buffer_pid),
    do: CoreEditing.select_inner_word(buf, pos)

  def compute_text_object_range(buf, pos, :around, :word, _buffer_pid),
    do: CoreEditing.select_around_word(buf, pos)

  def compute_text_object_range(buf, pos, :inner, {:quote, q}, _buffer_pid),
    do: CoreEditing.select_inner_quotes(buf, pos, q)

  def compute_text_object_range(buf, pos, :around, {:quote, q}, _buffer_pid),
    do: CoreEditing.select_around_quotes(buf, pos, q)

  def compute_text_object_range(buf, pos, :inner, {:paren, open, close}, _buffer_pid),
    do: CoreEditing.select_inner_parens(buf, pos, open, close)

  def compute_text_object_range(buf, pos, :around, {:paren, open, close}, _buffer_pid),
    do: CoreEditing.select_around_parens(buf, pos, open, close)

  def compute_text_object_range(buf, pos, :inner, :paragraph, _buffer_pid),
    do: CoreEditing.select_inner_paragraph(buf, pos)

  def compute_text_object_range(buf, pos, :around, :paragraph, _buffer_pid),
    do: CoreEditing.select_around_paragraph(buf, pos)

  def compute_text_object_range(buf, pos, :inner, :sentence, _buffer_pid),
    do: CoreEditing.select_inner_sentence(buf, pos)

  def compute_text_object_range(buf, pos, :around, :sentence, _buffer_pid),
    do: CoreEditing.select_around_sentence(buf, pos)

  def compute_text_object_range(_buf, _pos, modifier, :minga_change, buffer_pid) do
    case Buffer.review_text_object(buffer_pid, modifier, :range) do
      {:range, first, last} -> {first, last}
      :empty -> nil
    end
  end

  def compute_text_object_range(_buf, _pos, _modifier, _spec, _buffer_pid), do: nil

  @doc """
  Moves the buffer cursor by `delta` visible lines, clamping to the first and last line.

  A closed fold in `folds` counts as one line, so the cursor lands on a line the window shows, never inside a fold.
  The column stays, clamped to the target line's last grapheme.
  """
  @spec page_move(pid(), FoldMap.t(), integer()) :: :ok
  def page_move(buf, %FoldMap{} = folds, delta) when is_integer(delta) do
    Buffer.apply_motion(buf, fn doc, {line, col} ->
      last_visible = max(FoldMap.visible_line_count(folds, Document.line_count(doc)) - 1, 0)
      visible = FoldMap.buffer_to_visible(folds, line)

      target_line =
        FoldMap.visible_to_buffer(folds, (visible + delta) |> max(0) |> min(last_visible))

      {target_line, page_column(doc, target_line, col)}
    end)
  end

  @doc "Moves the buffer cursor to `line` for a page motion, keeping its column clamped to the line's last grapheme."
  @spec page_move_to(pid(), non_neg_integer()) :: :ok
  def page_move_to(buf, line) when is_integer(line) and line >= 0 do
    Buffer.apply_motion(buf, fn doc, {_line, col} ->
      target_line = min(line, max(Document.line_count(doc) - 1, 0))
      {target_line, page_column(doc, target_line, col)}
    end)
  end

  @spec page_column(Document.t(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp page_column(doc, line, col) do
    case Document.lines(doc, line, 1) do
      [text] when byte_size(text) > 0 -> min(col, Unicode.last_grapheme_byte_offset(text))
      _ -> 0
    end
  end

  @doc "Returns a human-readable name for the buffer (buffer name, basename, or `[no file]`)."
  @spec buffer_display_name(pid()) :: String.t()
  def buffer_display_name(buf) do
    case Buffer.buffer_name(buf) do
      nil ->
        case Buffer.file_path(buf) do
          nil -> "[no file]"
          path -> Path.basename(path)
        end

      name ->
        name
    end
  end
end
