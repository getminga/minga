defmodule Minga.API do
  @moduledoc """
  Public API for interacting with the editor from config commands and eval (`SPC ;`).

  Provides user-friendly functions for common editor operations. All
  functions default to the running `MingaEditor` GenServer and the
  active buffer. Pass an explicit `editor` PID to target a different
  instance.

  ## Usage from eval

      # SPC ; Minga.API.insert("hello")
      # SPC ; Minga.API.save()
      # SPC ; Minga.API.cursor()
      # SPC ; Minga.API.open("lib/minga.ex")

  ## Error handling

  Functions return `{:ok, result}` or `{:error, reason}` where
  possible. They never raise on bad input.
  """

  alias Minga.Buffer
  alias Minga.Config.CommandFindings
  alias Minga.Config.CommandInput

  @typedoc "Editor GenServer reference."
  @type editor :: GenServer.server()

  @default_editor MingaEditor

  # ── Buffer-level functions ──────────────────────────────────────────────────
  # These call Buffer directly for speed (no Editor GenServer round-trip).

  @doc """
  Inserts text at the current cursor position in the active buffer.

  ## Examples

      Minga.API.insert("hello world")
      Minga.API.insert("\\n")  # insert a newline
  """
  @doc minga_help: :command
  @spec insert(String.t(), editor()) :: :ok | {:error, :no_buffer}
  def insert(text, editor \\ @default_editor) when is_binary(text) do
    with_buffer(editor, fn buf ->
      Enum.each(String.graphemes(text), &Buffer.insert_char(buf, &1))
      :ok
    end)
  end

  @doc """
  Reads the full text of a buffer, including unsaved edits.

  `content()` reads the active buffer in the default editor at the time of the call.
  Pass an editor reference as `content(editor)` to read its live active buffer.

  In a command defined with `Minga.Config.command/3`, use `content(input)` to read its captured text.
  This is the text in the invoking pane's buffer when you ran the command.
  It includes unsaved edits and stays the same if you edit again or change focus.

  Both forms return `{:ok, text}` or `{:error, :no_buffer}`.

      case Minga.API.content(input) do
        {:ok, text} -> Minga.API.message("Bytes: \#{byte_size(text)}")
        {:error, :no_buffer} -> Minga.API.message("No active buffer")
      end

  See `Minga.Config.command/3` for the complete "Count nonblank lines" command.
  """
  @doc minga_help: :command,
       minga_search: ["read unsaved buffer text", "get buffer contents"],
       minga_search_shorthand: ["buffer content"]
  @spec content(CommandInput.t()) :: {:ok, String.t()} | {:error, :no_buffer}
  @spec content(editor()) :: {:ok, String.t()} | {:error, :no_buffer}
  def content(source \\ @default_editor)

  def content(editor) when is_pid(editor) or is_atom(editor) or is_tuple(editor) do
    with_buffer(editor, fn buf ->
      {:ok, Buffer.content(buf)}
    end)
  end

  def content(input), do: CommandInput.content(input)

  @extension_guide Path.expand("../../docs/EXTENSION_API.md", __DIR__)
  @external_resource @extension_guide
  @review_check_example @extension_guide
                        |> File.read!()
                        |> String.split("## Try a review command on an unsaved buffer\n",
                          parts: 2
                        )
                        |> List.last()
                        |> String.split("## Your first extension\n", parts: 2)
                        |> List.first()

  @doc ~S"""
       Returns findings from a custom config command for the exact buffer revision it read.

       For a newly authored review check that should run on the current unsaved buffer, use the live trial form below. It gives the reviewer an explicit way to inspect, authorize and run the exact proposal in the command picker. The config callback form further down is for commands the user has chosen to install in trusted configuration.

       ## Live review check
       """ <>
         @review_check_example <>
         ~S"""

         ## Trusted config command

         Read `Minga.API.content(input)` and return `Minga.API.findings(input, title, rows)` as the callback's final value. Minga publishes the named Quickfix list when the captured revision is still current. The input includes unsaved edits, and the check leaves the file on disk as it was.

         Each row has `line` (zero-based), `column` (a zero-based UTF-8 byte offset at a caret boundary) and `message` (single-line text). Quickfix displays one-based line numbers and preserves row order and duplicates. An empty list reports zero findings and clears the current results. Returning `{:error, reason}` or invalid rows leaves the prior list in place.

         Add this config example to `config.exs` and reload your configuration. On an open buffer, choose **Find unfinished comments** in **Execute command**. Use Return or click a Quickfix row to visit it. `]q` and `[q` step through the same locations.

         ## Find unfinished comments

         ```elixir
         use Minga.Config

         command :unfinished_comments, "Find unfinished comments", fn input ->
           with {:ok, text} <- Minga.API.content(input) do
             rows =
               for {line, index} <- Enum.with_index(String.split(text, "\n")),
                   [{column, _}] <- Regex.scan(~r/\bTODO\b/u, line, return: :index) do
                 %{line: index, column: column, message: "TODO"}
               end

             Minga.API.findings(input, "Unfinished comments", rows)
           end
         end
         ```
         """
  @doc minga_help: :command,
       minga_examples: [unfinished_comments: "Find unfinished comments"],
       minga_search: [
         "return findings from a config command",
         "publish jumpable Quickfix results from a config command",
         "populate Quickfix with locations in unsaved text",
         "list findings and jump to each match in an unsaved buffer"
       ],
       minga_search_shorthand: ["quickfix findings", "command findings"]
  @spec findings(CommandInput.t(), String.t(), [CommandFindings.row()]) ::
          CommandFindings.t() | {:error, :wrong_input}
  def findings(input, title, rows), do: CommandFindings.new(input, title, rows)

  @doc """
  Returns the live cursor position as `{line, col}`. Both coordinates are zero-based, and the column is a UTF-8 byte offset.

  ## Examples

      {:ok, {line, col}} = Minga.API.cursor()
  """
  @doc minga_help: :command, minga_search: ["get cursor position", "read current line and column"]
  @spec cursor(editor()) :: {:ok, {non_neg_integer(), non_neg_integer()}} | {:error, :no_buffer}
  def cursor(editor \\ @default_editor) do
    with_buffer(editor, fn buf ->
      {:ok, Buffer.cursor(buf)}
    end)
  end

  @doc """
  Moves the live cursor to a zero-based line and UTF-8 byte column.

  This changes the cursor in the current buffer.
  Use `Minga.API.findings/3` to return a list of locations in a command's captured text.

  ## Examples

      Minga.API.move_to(0, 0)   # go to start of file
      Minga.API.move_to(10, 5)  # line 11, byte offset 5
  """
  @doc minga_help: :command, minga_search: ["jump to a numbered line", "go to a line and column"]
  @spec move_to(non_neg_integer(), non_neg_integer(), editor()) ::
          :ok | {:error, :no_buffer}
  def move_to(line, col, editor \\ @default_editor)
      when is_integer(line) and is_integer(col) and line >= 0 and col >= 0 do
    with_buffer(editor, fn buf ->
      Buffer.move_to(buf, {line, col})
      :ok
    end)
  end

  @doc """
  Returns the number of lines in the active buffer.

  ## Examples

      {:ok, count} = Minga.API.line_count()
  """
  @doc minga_help: :command
  @spec line_count(editor()) :: {:ok, non_neg_integer()} | {:error, :no_buffer}
  def line_count(editor \\ @default_editor) do
    with_buffer(editor, fn buf ->
      {:ok, Buffer.line_count(buf)}
    end)
  end

  # ── Editor-level functions ─────────────────────────────────────────────────
  # These go through the Editor GenServer for state coordination.

  @doc """
  Saves the active buffer to disk.

  ## Examples

      :ok = Minga.API.save()
  """
  @doc minga_help: :command
  @spec save(editor()) :: :ok | {:error, term()}
  def save(editor \\ @default_editor) do
    GenServer.call(editor, :api_save)
  end

  @doc """
  Opens a file in the editor. If the file is already open, switches to it.

  ## Examples

      :ok = Minga.API.open("lib/minga.ex")
  """
  @doc minga_help: :command, minga_search: ["open a file", "switch to a file by path"]
  @spec open(String.t(), editor()) :: :ok | {:error, term()}
  def open(file_path, editor \\ @default_editor) when is_binary(file_path) do
    GenServer.call(editor, {:open_file, file_path})
  end

  @doc """
  Reports a message in the `*Messages*` buffer.

  The message is broadcast to the running editor.
  The optional editor argument is accepted for compatibility.

  ## Examples

      Minga.API.message("Build completed!")
  """
  @doc minga_help: :command
  @spec message(String.t(), editor()) :: :ok
  def message(text, _editor \\ @default_editor) when is_binary(text) do
    Minga.Events.broadcast(:log_message, %Minga.Events.LogMessageEvent{
      text: text,
      level: :info,
      lifecycle?: true
    })
  end

  @doc """
  Returns the current editor mode (e.g. `:normal`, `:insert`, `:visual`).

  ## Examples

      :normal = Minga.API.mode()
  """
  @doc minga_help: :command
  @spec mode(editor()) :: Minga.Mode.mode()
  def mode(editor \\ @default_editor) do
    GenServer.call(editor, :api_mode)
  end

  @doc """
  Executes an editor command by name. Parser-backed commands join the editor's
  ordered input stream and may finish after this call returns.

  Commands are the same atoms used internally (e.g. `:save`, `:undo`,
  `:move_down`, `:buffer_next`). See `Minga.Command.Registry` for
  the full list.

  ## Examples

      Minga.API.execute(:undo)
      Minga.API.execute(:buffer_next)
      Minga.API.execute({:goto_line, 42})
  """
  @doc minga_help: :command
  @spec execute(Minga.Mode.command(), editor()) :: :ok
  def execute(command, editor \\ @default_editor) do
    GenServer.call(editor, {:api_execute_command, command})
  end

  @doc "Detaches this editor from the active remote conversation without stopping it on the server. Returns `{:error, :not_attached}` if no remote conversation is attached."
  @doc minga_help: :command
  @spec detach_remote_session(editor()) :: :ok | {:error, :not_attached | :detach_failed}
  def detach_remote_session(editor \\ @default_editor),
    do: GenServer.call(editor, :terminal_detach, 10_000)

  # ── Fold operations ─────────────────────────────────────────────────────────

  @doc """
  Toggles the fold at the cursor line in the active window.
  """
  @doc minga_help: :command
  @spec fold_toggle(editor()) :: :ok
  def fold_toggle(editor \\ @default_editor) do
    execute(:fold_toggle, editor)
  end

  @doc """
  Folds all available ranges in the active window.
  """
  @doc minga_help: :command
  @spec fold_all(editor()) :: :ok
  def fold_all(editor \\ @default_editor) do
    execute(:fold_close_all, editor)
  end

  @doc """
  Unfolds all folds in the active window.
  """
  @doc minga_help: :command
  @spec unfold_all(editor()) :: :ok
  def unfold_all(editor \\ @default_editor) do
    execute(:fold_open_all, editor)
  end

  @doc """
  Sets the available fold ranges for the active window.

  Extensions call this to provide fold ranges computed from their own
  logic (e.g., org-mode heading ranges). The editor will preserve any
  existing folds that match the new ranges.
  """
  @doc minga_help: :command
  @spec set_fold_ranges([Minga.Editing.Fold.Range.t()], editor()) :: :ok
  def set_fold_ranges(ranges, editor \\ @default_editor) when is_list(ranges) do
    GenServer.call(editor, {:api_set_fold_ranges, ranges})
  end

  # ── Private helpers ──────────────────────────────────────────────────────────

  @spec with_buffer(editor(), (pid() -> result)) :: result | {:error, :no_buffer}
        when result: term()
  defp with_buffer(editor, fun) do
    case GenServer.call(editor, :api_active_buffer) do
      {:ok, buf} -> fun.(buf)
      {:error, _} = err -> err
    end
  end
end
