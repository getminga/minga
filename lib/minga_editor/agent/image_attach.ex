defmodule MingaEditor.Agent.ImageAttach do
  @moduledoc """
  Attaching image files to the agent composer as numbered markers.

  A paste made only of image file paths (what a terminal pastes when files are dropped on it) starts an attach here. The flow has three steps, none of which reads a file on the Editor:

  1. `paste/2` records where the markers go as a buffer local mark, which follows any typing that happens meanwhile, and starts a worker that reads and checks the files (`MingaAgent.ImageInput`).
  2. `read/3` takes the worker's answer. If a path names no file, the paste was not a drop after all and its text goes in as typed. If any file is refused, nothing is attached and each file gets a `*Messages*` line. Otherwise the images go to the session, which stores copies with the saved draft (`DraftWorkflow.attach_images/4`).
  3. `settle/4` runs when the session answers. Numbers are given and markers inserted only then, so a failed store uses up no number.

  Every attach attempt leaves one `*Messages*` line per file, naming it by its full path, so a notice the user missed can still be found.
  """

  alias Minga.Buffer
  alias MingaAgent.DraftImages
  alias MingaAgent.ImageInput
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State

  @typedoc "A paste being read: whose composer, where the markers go and what was pasted."
  @type attempt :: %{
          owner: String.t(),
          buffer: pid(),
          mark: String.t(),
          text: String.t(),
          paths: [String.t(), ...],
          mode: :insert | :normal
        }

  @typedoc "One file the session is storing, with the number it gets if the store succeeds."
  @type file :: %{
          object_id: DraftImages.object_id(),
          number: pos_integer(),
          path: String.t(),
          media_type: String.t(),
          byte_size: non_neg_integer()
        }

  @typedoc "An attach waiting for the session's answer."
  @type pending :: %{
          buffer: pid(),
          mark: String.t(),
          mode: :insert | :normal,
          files: [file(), ...]
        }

  @typedoc "What the worker found for each path, in paste order, or `:unread` when it could not run."
  @type read_result ::
          [{String.t(), {:ok, ImageInput.image()} | {:error, ImageInput.refusal()}}] | :unread

  @doc """
  Starts attaching the images a paste names, or answers `:not_images` so the paste goes in as text.

  In Insert mode the markers go at the cursor; in Normal mode they go after the character under it, as `p` puts.
  """
  @spec paste(State.t(), String.t()) :: {:ok, State.t()} | :not_images
  def paste(%State{} = state, text) when is_binary(text) do
    with {:ok, paths} <- ImageInput.parse_paths(text),
         %UIState{panel: %{prompt_buffer: buffer}} when is_pid(buffer) <-
           state.workspace.agent_ui,
         owner when is_binary(owner) <- DraftWorkflow.front_owner(state) do
      mode = if Minga.Editing.mode(state) == :insert, do: :insert, else: :normal
      mark = "image-attach:" <> Integer.to_string(System.unique_integer([:positive]))
      :ok = Buffer.set_local_mark_at(buffer, mark, insert_position(buffer, mode))

      read_off_editor(state, %{
        owner: owner,
        buffer: buffer,
        mark: mark,
        text: text,
        paths: paths,
        mode: mode
      })

      {:ok, state}
    else
      _not_images -> :not_images
    end
  end

  @spec insert_position(pid(), :insert | :normal) :: Buffer.position()
  defp insert_position(buffer, :insert), do: Buffer.cursor(buffer)

  defp insert_position(buffer, :normal) do
    {line, col} = Buffer.cursor(buffer)
    [text] = Buffer.lines(buffer, line, 1)

    case text |> binary_part(col, byte_size(text) - col) |> String.next_grapheme() do
      {grapheme, _rest} -> {line, col + byte_size(grapheme)}
      nil -> {line, col}
    end
  end

  @spec read_off_editor(State.t(), attempt()) :: :ok
  defp read_off_editor(%State{effect_scheduler: scheduler}, attempt) when scheduler != nil do
    editor = self()
    read = fn -> send(editor, {:composer_images_read, attempt, read_files(attempt.paths)}) end

    case Task.Supervisor.start_child(EffectScheduler.task_supervisor(scheduler), read) do
      {:ok, _worker} -> :ok
      {:error, _reason} -> send(editor, {:composer_images_read, attempt, :unread})
    end

    :ok
  end

  # Bare test editors have no scheduler; the read happens here.
  defp read_off_editor(%State{}, attempt) do
    send(self(), {:composer_images_read, attempt, read_files(attempt.paths)})
    :ok
  end

  @spec read_files([String.t()]) :: read_result()
  defp read_files(paths) do
    Enum.map(paths, fn path -> {path, ImageInput.read(path)} end)
  rescue
    _error -> :unread
  end

  @doc "Takes the worker's answer for a paste and attaches, refuses, or pastes the text as typed."
  @spec read(State.t(), attempt(), read_result()) :: State.t()
  def read(state, attempt, :unread) do
    files = Enum.map(attempt.paths, &{&1, {:error, {:unreadable, "it could not be read"}}})
    refuse(state, attempt, files)
  end

  def read(state, attempt, results) do
    cond do
      Enum.any?(results, &match?({_path, {:error, :not_found}}, &1)) ->
        paste_as_text(state, attempt)

      Enum.any?(results, &match?({_path, {:error, _reason}}, &1)) ->
        refuse(state, attempt, results)

      true ->
        images = for {_path, {:ok, image}} <- results, do: image
        DraftWorkflow.attach_images(state, attempt.owner, images, attempt)
    end
  end

  # A path that names no file means this was typed or copied text, not a drop.
  @spec paste_as_text(State.t(), attempt()) :: State.t()
  defp paste_as_text(state, %{buffer: buffer, mark: mark, text: text}) do
    case take_mark(buffer, mark) do
      {:ok, position} ->
        if front_buffer?(state, buffer) and Buffer.cursor(buffer) == position,
          do:
            Workflow.install_agent_ui(
              state,
              PromptBuffer.insert_paste(state.workspace.agent_ui, text)
            ),
          else: insert_at(buffer, position, DraftImages.strip(text), state)

      :unset ->
        state
    end
  catch
    :exit, _reason -> state
  end

  @spec front_buffer?(State.t(), pid()) :: boolean()
  defp front_buffer?(
         %{workspace: %{agent_ui: %UIState{panel: %{prompt_buffer: buffer}}}},
         buffer
       ),
       do: true

  defp front_buffer?(_state, _buffer), do: false

  @spec insert_at(pid(), Buffer.position(), String.t(), State.t()) :: State.t()
  defp insert_at(buffer, {line, col}, text, state) do
    _ = Buffer.apply_edit(buffer, line, col, line, col, text, Minga.Buffer.EditSource.user())
    state
  end

  @spec refuse(State.t(), attempt(), [
          {String.t(), {:ok, ImageInput.image()} | {:error, ImageInput.refusal()}}
        ]) ::
          State.t()
  defp refuse(state, %{buffer: buffer, mark: mark}, results) do
    _ = take_mark(buffer, mark)

    Enum.each(results, fn
      {path, {:error, reason}} ->
        Minga.Log.message(:warning, :agent, ImageInput.refusal_message(path, reason))

      {path, {:ok, _image}} ->
        Minga.Log.message(
          :warning,
          :agent,
          "Not attached: #{path}, because another file in the same paste could not be attached"
        )
    end)

    {path, {:error, reason}} = Enum.find(results, &match?({_path, {:error, _}}, &1))

    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      ImageInput.refusal_message(Path.basename(path), reason)
    )
  end

  @typedoc "An attach held until the draft's current write finishes: the paste and its read files."
  @type held :: {attempt(), read_result()}

  @doc "Builds the held record for images read and checked but not yet stored."
  @spec held(attempt(), [MingaAgent.ImageInput.image(), ...]) :: held()
  def held(attempt, images), do: {attempt, for(image <- images, do: {image.path, {:ok, image}})}

  @doc "Builds the record kept while the session stores the images."
  @spec pending(attempt(), [file(), ...]) :: pending()
  def pending(attempt, files),
    do: %{buffer: attempt.buffer, mark: attempt.mark, mode: attempt.mode, files: files}

  @doc """
  Finishes the attach a session answer belongs to: on success, installs the images and inserts their markers at the mark; on failure, records each file as not attached. Answers that belong to no image attach pass through unchanged.
  """
  @spec settle(UIState.t(), reference(), term(), term()) :: {term(), UIState.t()}
  def settle(%UIState{} = ui, ref, outcome, result) do
    case UIState.take_image_attach(ui, ref) do
      {nil, ui} -> {outcome, ui}
      {pending, ui} -> settle_pending(ui, pending, outcome, result)
    end
  end

  @spec settle_pending(UIState.t(), pending(), term(), term()) :: {term(), UIState.t()}
  defp settle_pending(ui, pending, :images_attached, {:ok, _revision, {:images, added}}) do
    ui = UIState.put_draft_images(ui, added)
    place_markers(pending, Enum.map(added, &elem(&1, 0)))
    {{:images_attached, pending.files}, ui}
  end

  defp settle_pending(ui, pending, _outcome, _result) do
    _ = take_mark(pending.buffer, pending.mark)
    {{:images_not_attached, pending.files, :not_saved}, ui}
  end

  # The markers go in as one edit, so one undo takes them all out. A space follows
  # them when the next character is not whitespace, so typing can go on.
  @spec place_markers(pending(), [DraftImages.object_id()]) :: :ok
  defp place_markers(%{buffer: buffer, mark: mark, mode: mode}, object_ids) do
    with {:ok, {line, col} = position} <- take_mark(buffer, mark) do
      [line_text] = Buffer.lines(buffer, line, 1)
      after_mark = binary_part(line_text, col, byte_size(line_text) - col)
      space = if String.match?(after_mark, ~r/\A\s/u), do: "", else: " "
      text = Enum.map_join(object_ids, &DraftImages.marker/1) <> space

      if mode == :insert and Buffer.cursor(buffer) == position do
        Buffer.insert_text(buffer, text)
      else
        _ = Buffer.apply_edit(buffer, line, col, line, col, text, Minga.Buffer.EditSource.user())
      end
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  @spec take_mark(pid(), String.t()) :: {:ok, Buffer.position()} | :unset
  defp take_mark(buffer, mark) do
    result = Buffer.local_mark(buffer, mark)
    :ok = Buffer.delete_local_mark(buffer, mark)
    result
  catch
    :exit, _reason -> :unset
  end

  @doc """
  Checks text about to be put into the composer. A marker whose image is already in the message is left out, and so is a second copy within the put, so a message never holds the same image twice; the notice says which. A put with a count would repeat its images, so a put that carries one goes in once.

  A put into any other buffer is unchanged.
  """
  @spec composer_put(State.t(), pid(), String.t() | nil, pos_integer()) ::
          {String.t() | nil, pos_integer(), State.t()}
  def composer_put(
        %{workspace: %{agent_ui: %UIState{panel: %{prompt_buffer: buf, draft_images: images}}}} =
          state,
        buf,
        text,
        count
      )
      when is_binary(text) do
    if DraftImages.markers?(text),
      do: put_markers(state, images, Buffer.content(buf), text, count),
      else: {text, count, state}
  end

  def composer_put(state, _buf, text, count), do: {text, count, state}

  @spec put_markers(State.t(), DraftImages.t(), String.t(), String.t(), pos_integer()) ::
          {String.t(), pos_integer(), State.t()}
  defp put_markers(state, images, draft, text, count) do
    present = images |> DraftImages.live_ids(draft) |> MapSet.new()
    {kept, repeated} = drop_present_markers(text, images, present)

    case DraftImages.live_ids(images, kept) do
      [] ->
        {kept, count, report_repeated(state, repeated)}

      carried when count > 1 ->
        repeated = Enum.uniq(repeated ++ numbers(images, carried))
        {kept, 1, report_repeated(state, Enum.sort(repeated))}

      _carried ->
        {kept, 1, report_repeated(state, repeated)}
    end
  end

  @spec numbers(DraftImages.t(), [DraftImages.object_id()]) :: [pos_integer()]
  defp numbers(images, object_ids) do
    for object_id <- object_ids,
        {:ok, image} = DraftImages.fetch(images, object_id),
        do: image.number
  end

  @spec drop_present_markers(String.t(), DraftImages.t(), MapSet.t()) ::
          {String.t(), [pos_integer()]}
  defp drop_present_markers(text, images, present) do
    {pieces, {_seen, repeated}} =
      ~r/[\x{100000}-\x{10FFFD}]/u
      |> Regex.split(text, include_captures: true)
      |> Enum.map_reduce({present, []}, &keep_first_marker(&1, &2, images))

    {Enum.join(pieces), repeated |> Enum.uniq() |> Enum.sort()}
  end

  # A known marker already seen (in the draft or earlier in this put) is left out and its number noted.
  @spec keep_first_marker(String.t(), {MapSet.t(), [pos_integer()]}, DraftImages.t()) ::
          {String.t(), {MapSet.t(), [pos_integer()]}}
  defp keep_first_marker(piece, {seen, repeated} = acc, images) do
    with <<codepoint::utf8>> <- piece,
         {:ok, object_id} <- DraftImages.object_id(codepoint),
         {:ok, image} <- DraftImages.fetch(images, object_id) do
      if MapSet.member?(seen, object_id),
        do: {"", {seen, [image.number | repeated]}},
        else: {piece, {MapSet.put(seen, object_id), repeated}}
    else
      _text_or_unknown -> {piece, acc}
    end
  end

  @spec report_repeated(State.t(), [pos_integer()]) :: State.t()
  defp report_repeated(state, []), do: state

  defp report_repeated(state, [number]),
    do:
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "Image #{number} is already in this message"
      )

  defp report_repeated(state, numbers) do
    {init, [last]} = Enum.split(numbers, -1)
    names = Enum.map_join(init, ", ", &"Image #{&1}") <> " and Image #{last}"

    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "#{names} are already in this message"
    )
  end

  @doc "Writes the `*Messages*` lines for files that were attached and returns the modeline notice."
  @spec record_attached([file(), ...]) :: String.t()
  def record_attached(files) do
    Enum.each(files, fn file ->
      Minga.Log.message(
        :info,
        :agent,
        "Attached #{file.path} as Image #{file.number} · #{ImageInput.format_name(file.media_type)} · #{ImageInput.format_size(file.byte_size)}"
      )
    end)

    case files do
      [file] ->
        "Attached #{Path.basename(file.path)} as Image #{file.number}"

      [first | _] ->
        last = Enum.max_by(files, & &1.number)
        "Attached #{length(files)} images as Image #{first.number} to Image #{last.number}"
    end
  end

  @doc "Writes the `*Messages*` lines for files that could not be stored and returns the modeline notice."
  @spec record_not_attached(
          [%{path: String.t()}, ...],
          :not_saved | :private | :not_ready | :exhausted
        ) ::
          String.t()
  def record_not_attached(files, reason) do
    why = not_attached_reason(reason)

    Enum.each(files, fn file ->
      Minga.Log.message(:warning, :agent, "Not attached: #{file.path}, because #{why}")
    end)

    case files do
      [file] -> "Not attached: #{Path.basename(file.path)}, because #{why}"
      _many -> "Not attached: #{length(files)} images, because #{why}"
    end
  end

  @spec not_attached_reason(:not_saved | :private | :not_ready | :exhausted) :: String.t()
  defp not_attached_reason(:not_saved), do: "the draft could not be saved. Try again"
  defp not_attached_reason(:private), do: "images cannot be attached to credential input"

  defp not_attached_reason(:exhausted),
    do: "this conversation has attached as many images as it can. Start a new conversation"

  defp not_attached_reason(:not_ready),
    do: "the composer is not ready to save attachments. Try again in a moment"
end
