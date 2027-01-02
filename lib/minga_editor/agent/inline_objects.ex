defmodule MingaEditor.Agent.InlineObjects do
  @moduledoc """
  Runs what a frontend asks of an inline object it drew over the composer's text: today, an image marker.

  A marker is one character in the prompt buffer, so every action here is an ordinary edit of that buffer or a read of the draft's image table:

  - `:remove` deletes the marker as one edit. Its image stays in the table until the draft is sent or cleared, so `u` brings back the marker and its image together.
  - `{:move, position}` moves the marker to where it was dropped, as one edit, keeping its object id, number and image.
  - `:open` opens the draft's stored copy in the system's image app (`MingaEditor.Agent.ImageOpen`), only when the frontend runs on the core's machine.
  - `:menu` opens the act menu with Open image and Remove image, which run the same actions.

  An object id whose marker is not in the draft, because it was deleted or the draft changed, does nothing.
  """

  alias Minga.Buffer
  alias Minga.Buffer.TextSnapshot
  alias Minga.Frontend.Adapter.GUI.AssetEncoder
  alias MingaAgent.DraftFileMentions
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftImages.Image
  alias MingaEditor.Agent.DraftSave
  alias MingaEditor.Agent.ImageOpen
  alias MingaEditor.Agent.PromptInput
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.View.PromptRenderWindow
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State

  @typedoc "What a frontend asks of an inline object."
  @type action ::
          :open | :remove | :menu | {:move, MingaEditor.Frontend.Protocol.GUI.text_position()}

  @typedoc "Where a marker sits: the text and buffer snapshot it was found in, and its position."
  @type found :: {String.t(), TextSnapshot.identity(), Buffer.position()}

  @doc "Returns `{:ok, object_id, image}` when the composer cursor sits on a live image marker."
  @spec at_cursor(State.t()) :: {:ok, DraftImages.object_id(), Image.t()} | :error
  def at_cursor(%State{workspace: %{agent_ui: %UIState{panel: panel}}}) do
    with %{history_preview: nil, prompt_buffer: buffer, draft_images: images} when is_pid(buffer) <-
           panel,
         false <- DraftImages.empty?(images),
         %TextSnapshot{content: content} <- Buffer.text_snapshot(buffer),
         cursor <- Buffer.cursor(buffer),
         pos <- offset(content, cursor),
         {:ok, codepoint} <- codepoint_at(content, pos),
         {:ok, object_id} <- DraftImages.object_id(codepoint),
         {:ok, image} <- DraftImages.fetch(images, object_id) do
      {:ok, object_id, image}
    else
      _no_marker -> :error
    end
  catch
    :exit, _reason -> :error
  end

  def at_cursor(%State{}), do: :error

  @spec codepoint_at(String.t(), non_neg_integer()) :: {:ok, non_neg_integer()} | :error
  defp codepoint_at(content, pos) when pos < byte_size(content) do
    case binary_part(content, pos, byte_size(content) - pos) do
      <<codepoint::utf8, _rest::binary>> -> {:ok, codepoint}
      _invalid -> :error
    end
  end

  defp codepoint_at(_content, _pos), do: :error

  @doc "Opens the preview popover (GUI) or prints the spoken label (TUI) for the marker at the composer cursor."
  @spec preview(State.t()) :: State.t()
  def preview(%State{} = state) do
    case at_cursor(state) do
      {:ok, object_id, image} ->
        if Capabilities.semantic_ui?(state.frontend.capabilities) do
          cmd =
            AssetEncoder.encode_inline_object_preview(
              PromptRenderWindow.prompt_window_id(),
              object_id
            )

          _ = MingaEditor.Frontend.send_commands(state.frontend.port_manager, [cmd])
          state
        else
          NoticeWorkflow.publish(state, DraftImages.spoken_label(image))
        end

      :error ->
        state
    end
  end

  @doc "Runs an action on the composer object `object_id`. A stale or unknown object id does nothing."
  @spec run(State.t(), pos_integer(), action()) :: State.t()
  def run(%State{} = state, object_id, action) when is_integer(object_id) do
    if DraftFileMentions.object_id_in_range?(object_id) do
      run_file_mention(state, object_id, action)
    else
      run_image(state, object_id, action)
    end
  catch
    :exit, _reason -> state
  end

  @spec run_file_mention(State.t(), DraftFileMentions.object_id(), action()) :: State.t()
  defp run_file_mention(%State{} = state, object_id, :remove) do
    marker = DraftFileMentions.marker(object_id)

    with %UIState{
           panel: %{history_preview: nil, prompt_buffer: buffer, draft_file_mentions: mentions}
         }
         when is_pid(buffer) <- state.workspace.agent_ui,
         {:ok, _path} <- DraftFileMentions.fetch(mentions, object_id),
         {:ok, {_content, snapshot, position}} <- locate_marker(buffer, marker) do
      _ = replace(buffer, snapshot, position, byte_size(marker), "")
      state
    else
      _stale -> state
    end
  end

  defp run_file_mention(%State{} = state, _object_id, _action), do: state

  @spec run_image(State.t(), pos_integer(), action()) :: State.t()
  defp run_image(%State{} = state, object_id, action) do
    with %UIState{panel: %{history_preview: nil, prompt_buffer: buffer, draft_images: images}}
         when is_pid(buffer) <-
           state.workspace.agent_ui,
         {:ok, image} <- DraftImages.fetch(images, object_id),
         {:ok, found} <- locate_marker(buffer, DraftImages.marker(object_id)) do
      perform(state, buffer, object_id, image, found, action)
    else
      _stale -> state
    end
  end

  @spec perform(State.t(), pid(), pos_integer(), Image.t(), found(), action()) :: State.t()
  defp perform(state, buffer, object_id, _image, {_content, snapshot, position}, :remove) do
    _ = replace(buffer, snapshot, position, byte_size(DraftImages.marker(object_id)), "")
    state
  end

  defp perform(state, buffer, object_id, _image, found, {:move, landing}) do
    case PromptInput.composer_position(state, landing) do
      {:ok, ^buffer, to} -> move(buffer, object_id, found, to)
      _elsewhere -> :ok
    end

    state
  end

  defp perform(state, _buffer, _object_id, image, _found, :open), do: open(state, image)

  defp perform(state, _buffer, object_id, image, _found, :menu),
    do:
      MingaEditor.Shell.Traditional.ActMenuWorkflow.open_target(
        state,
        {:inline_object, object_id, "Image #{image.number}"}
      )

  # The moved text spans from the earlier of the marker and the landing to the later, and is
  # rewritten in one replacement, so the move is one undo step. A landing at either edge of the
  # marker is inside the object itself and changes nothing.
  @spec move(pid(), pos_integer(), found(), Buffer.position()) :: :ok
  defp move(buffer, object_id, {content, snapshot, from}, {to_line, to_col} = to) do
    marker = DraftImages.marker(object_id)
    from_offset = offset(content, from)
    marker_end = from_offset + byte_size(marker)
    to_offset = offset(content, to)

    cond do
      to_offset in [from_offset, marker_end] ->
        :ok

      to_offset < from_offset ->
        between = binary_part(content, to_offset, from_offset - to_offset)
        # The cursor goes after the moved marker, as it does for a move to the right.
        if replace(buffer, snapshot, to, marker_end - to_offset, marker <> between) == :ok,
          do: Buffer.move_to(buffer, {to_line, to_col + byte_size(marker)})

      true ->
        between = binary_part(content, marker_end, to_offset - marker_end)
        replace(buffer, snapshot, from, to_offset - from_offset, between <> marker)
    end

    :ok
  end

  @spec replace(
          pid(),
          TextSnapshot.identity(),
          Buffer.position(),
          non_neg_integer(),
          String.t()
        ) :: :ok | :error
  defp replace(buffer, snapshot, position, length, text) do
    case Buffer.replace_byte_range_if_snapshot(buffer, snapshot, position, length, text) do
      {:ok, _identity} -> :ok
      {:error, _reason} -> :error
    end
  end

  # Finds the marker in the current text. The marker character is unique to its object.
  @spec locate_marker(pid(), String.t()) :: {:ok, found()} | :error
  defp locate_marker(buffer, marker) do
    %TextSnapshot{content: content} = snapshot = Buffer.text_snapshot(buffer)

    case :binary.match(content, marker) do
      {offset, _length} ->
        {:ok, {content, TextSnapshot.identity(snapshot), position_at(content, offset)}}

      :nomatch ->
        :error
    end
  end

  @spec position_at(String.t(), non_neg_integer()) :: Buffer.position()
  defp position_at(content, offset) do
    content
    |> binary_part(0, offset)
    |> :binary.matches("\n")
    |> Enum.reduce({0, offset}, fn {newline, 1}, {line, _col} ->
      {line + 1, offset - newline - 1}
    end)
  end

  @spec offset(String.t(), Buffer.position()) :: non_neg_integer()
  defp offset(content, {line, col}) do
    content
    |> String.split("\n")
    |> Enum.take(line)
    |> Enum.reduce(col, fn text, total -> total + byte_size(text) + 1 end)
  end

  # ── Open ─────────────────────────────────────────────────────────────

  @doc "Opens a sent transcript (`surface == 0`) or queued (`surface == 1`) image copy identified by `row_id` and `sha256`."
  @spec open_message_image(State.t(), 0 | 1, non_neg_integer(), String.t()) :: State.t()
  def open_message_image(%State{} = state, surface, row_id, sha256)
      when surface in [0, 1] and is_integer(row_id) and is_binary(sha256) do
    case find_message_image(state, surface, row_id, sha256) do
      {:ok, %{label: label, available?: false}} ->
        cannot_open(state, display_name(label), "its stored copy is no longer available")

      {:ok, %{label: label, reference: reference} = image} when reference != nil ->
        open_stored(state, display_name(label), image)

      {:ok, %{label: label}} ->
        cannot_open(state, display_name(label), "its stored copy is no longer available")

      :error ->
        state
    end
  end

  @spec find_message_image(State.t(), 0 | 1, non_neg_integer(), String.t()) ::
          {:ok, map()} | :error
  defp find_message_image(state, 0, row_id, sha256) when row_id > 0,
    do: find_transcript_image(state, row_id, sha256)

  defp find_message_image(state, 1, row_id, sha256) when row_id > 0,
    do: find_queue_image(state, row_id, sha256)

  defp find_message_image(_state, _surface, _row_id, _sha256), do: :error

  @spec find_transcript_image(State.t(), non_neg_integer(), String.t()) :: {:ok, map()} | :error
  defp find_transcript_image(
         %State{workspace: %{agent_ui: %UIState{panel: %{transcript: projection}}}},
         row_id,
         sha256
       ) do
    projection
    |> MingaEditor.Agent.UIState.TranscriptProjection.presentation()
    |> Enum.find_value(:error, &match_transcript_entry(&1, row_id, sha256))
  end

  defp find_transcript_image(_state, _row_id, _sha256), do: :error

  @spec match_transcript_entry(term(), non_neg_integer(), String.t()) :: {:ok, map()} | nil
  defp match_transcript_entry(entry, row_id, sha256) do
    {id, msg} = unwrap_transcript_entry(entry)

    if id == row_id do
      found_or_nil(match_user_image(msg, sha256))
    end
  end

  @spec unwrap_transcript_entry(term()) :: {non_neg_integer(), term()}
  defp unwrap_transcript_entry({:annotated, item, _annotations}),
    do: unwrap_transcript_entry(item)

  defp unwrap_transcript_entry({id, msg, _facts}) when is_integer(id), do: {id, msg}
  defp unwrap_transcript_entry({id, msg}) when is_integer(id), do: {id, msg}
  defp unwrap_transcript_entry(msg), do: {0, msg}

  @spec match_user_image(term(), String.t()) :: {:ok, map()} | :error
  defp match_user_image({:user, _text, atts}, sha256) when is_list(atts),
    do: find_by_sha256(atts, sha256)

  defp match_user_image({:user, _text, atts, :sent_now}, sha256) when is_list(atts),
    do: find_by_sha256(atts, sha256)

  defp match_user_image(_msg, _sha256), do: :error

  @spec find_queue_image(State.t(), non_neg_integer(), String.t()) :: {:ok, map()} | :error
  defp find_queue_image(
         %State{workspace: %{agent_ui: %UIState{queue: %{contents: contents}}}},
         row_id,
         sha256
       )
       when is_map(contents) do
    rows = Map.get(contents, :pending, []) ++ Map.get(contents, :removed, [])
    Enum.find_value(rows, :error, &match_queue_row(&1, row_id, sha256))
  end

  defp find_queue_image(_state, _row_id, _sha256), do: :error

  @spec match_queue_row(term(), non_neg_integer(), String.t()) :: {:ok, map()} | nil
  defp match_queue_row(%{identity: {id, _rev}, images: images}, row_id, sha256)
       when is_list(images) do
    if id == row_id do
      found_or_nil(find_by_sha256(images, sha256))
    end
  end

  defp match_queue_row(_row, _row_id, _sha256), do: nil

  @spec found_or_nil({:ok, map()} | :error) :: {:ok, map()} | nil
  defp found_or_nil({:ok, image}), do: {:ok, image}
  defp found_or_nil(:error), do: nil

  @spec find_by_sha256([map()], String.t()) :: {:ok, map()} | :error
  defp find_by_sha256(images, sha256) do
    case Enum.find(images, fn img -> is_map(img) and Map.get(img, :sha256) == sha256 end) do
      nil -> :error
      image -> {:ok, image}
    end
  end

  @spec open(State.t(), Image.t()) :: State.t()
  defp open(state, image), do: open_stored(state, image.number, image)

  @spec open_stored(State.t(), pos_integer() | String.t(), ImageOpen.openable()) :: State.t()
  defp open_stored(state, identifier, image) do
    cond do
      not MingaEditor.State.Frontend.local_to_core?(state.frontend) ->
        cannot_open(state, identifier, "the editor core runs on another machine")

      session = active_session(state) ->
        open_for_session(state, session, identifier, image)

      MingaEditor.State.Conversations.disconnected?(state, state.last_conversation) ->
        cannot_open(state, identifier, "the remote conversation is disconnected")

      true ->
        cannot_open(state, identifier, "its conversation is not running")
    end
  end

  @spec open_for_session(State.t(), pid(), pos_integer() | String.t(), ImageOpen.openable()) ::
          State.t()
  defp open_for_session(state, session, identifier, image) when node(session) != node() do
    case MingaEditor.Remote.SessionClient.driver(state, session) do
      %MingaEditor.Remote.SessionClient.Attachment{} = driver ->
        open_off_editor(state, session, driver, identifier, image)
        state

      nil ->
        cannot_open(state, identifier, "the remote conversation is disconnected")
    end
  end

  defp open_for_session(state, session, identifier, image) do
    open_off_editor(state, session, nil, identifier, image)
    state
  end

  @spec active_session(State.t()) :: pid() | nil
  defp active_session(%State{workspace: %{agent_ui: %UIState{} = agent_ui}}) do
    case {agent_ui.draft_save, agent_ui.connection} do
      {%DraftSave{target: {pid, _id}}, _} when is_pid(pid) -> pid
      {_, %{target: %{session: pid}}} when is_pid(pid) -> pid
      _none -> nil
    end
  end

  defp active_session(_state), do: nil

  @spec open_off_editor(
          State.t(),
          pid(),
          MingaEditor.Remote.SessionClient.Attachment.t() | nil,
          pos_integer() | String.t(),
          ImageOpen.openable()
        ) :: :ok
  defp open_off_editor(%State{effect_scheduler: scheduler}, session, driver, identifier, image)
       when scheduler != nil do
    editor = self()

    open = fn ->
      send(editor, {:composer_image_opened, identifier, open_image(session, image, driver)})
    end

    case Task.Supervisor.start_child(EffectScheduler.task_supervisor(scheduler), open) do
      {:ok, _worker} ->
        :ok

      {:error, _reason} ->
        send(editor, {:composer_image_opened, identifier, {:error, "it could not be started"}})
        :ok
    end
  end

  # Bare test editors have no scheduler; the open happens here.
  defp open_off_editor(%State{}, session, driver, identifier, image) do
    send(self(), {:composer_image_opened, identifier, open_image(session, image, driver)})
    :ok
  end

  @spec open_image(
          pid(),
          ImageOpen.openable(),
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
        ) :: :ok | {:error, String.t()}
  defp open_image(session, image, driver) do
    ImageOpen.open(session, image, driver)
  rescue
    _error -> {:error, "it could not be opened"}
  end

  @doc "Takes the answer of an Open image worker. An open that failed says why in a notice and a Warning line."
  @spec opened(State.t(), pos_integer() | String.t(), :ok | {:error, String.t()}) :: State.t()
  def opened(state, _identifier, :ok), do: state
  def opened(state, identifier, {:error, reason}), do: cannot_open(state, identifier, reason)

  @spec cannot_open(State.t(), pos_integer() | String.t(), String.t()) :: State.t()
  defp cannot_open(state, number, reason) when is_integer(number),
    do: cannot_open(state, "Image #{number}", reason)

  defp cannot_open(state, name, reason) when is_binary(name) do
    message = "Can't open #{name}: #{reason}"
    Minga.Log.message(:warning, :agent, message)
    NoticeWorkflow.publish(state, message)
  end

  @spec display_name(String.t() | nil) :: String.t()
  defp display_name(label) when is_binary(label),
    do: label |> String.trim_leading("[") |> String.trim_trailing("]")

  defp display_name(_other), do: "image"
end
