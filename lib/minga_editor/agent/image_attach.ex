defmodule MingaEditor.Agent.ImageAttach do
  @moduledoc """
  Attaching image files and raw image bytes to the agent composer as numbered markers.

  Three things start an attach here: a paste made only of image file paths (what a terminal pastes when files are dropped on it), through `paste/2`; files dropped on the native window's conversation, through `drop/4`; and raw image bytes dragged from another app with no backing file on disk, through `drop_data/4`. All three take the same three steps, none of which reads or hashes bytes on the Editor:

  1. The entry point records where the markers go as a buffer local mark, which follows any typing that happens meanwhile, and starts a worker that reads or checks the image bytes (`MingaAgent.ImageInput`).
  2. `read/3` takes the worker's answer. If a pasted path names no file, the paste was not a drop after all and its text goes in as typed. If any file or payload is refused, nothing is attached and each item gets a `*Messages*` line. Otherwise the images go to the session, which stores copies with the saved draft (`DraftWorkflow.attach_images/4`).
  3. `settle/4` runs when the session answers. Numbers are given and markers inserted only then, so a failed store uses up no number.

  A file drop differs from a paste in one way: a dropped file has no text meaning to fall back to, so files that are not PNG, JPEG, GIF or WebP images are skipped and the rest attach. A drop is answered once its outcome is known, with the sentence a screen reader speaks (`MingaEditor.Frontend.send_drop_result/4`).

  Every attach attempt leaves one `*Messages*` line per item, attached, refused or skipped. File drops name the item by its full path; raw image drops name it by its source application (`from <App>`) or `(dropped image data)` when the platform provides no source label, so a notice the user missed can still be found.
  """

  alias Minga.Buffer
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.ImageInput
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.PromptInput
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.RemoteHosts
  alias MingaEditor.EffectScheduler
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State
  alias MingaEditor.State.Conversations

  @typedoc "Where a drop's images came from: file paths or raw image bytes with an optional source app label."
  @type drop_source :: :files | {:data, String.t()}

  @typedoc "A drop or chooser attach being processed."
  @type drop :: %{
          required(:id) => non_neg_integer() | nil,
          required(:skipped) => [String.t()],
          required(:source) => drop_source(),
          optional(:skip_reasons) => [{String.t(), String.t()}],
          optional(:follow_up_texts) => [DraftAttachment.text_snapshot()],
          optional(:follow_up_owner) => String.t(),
          optional(:attached_images) => [file()],
          optional(:failed_images_notice) => String.t(),
          optional(:chooser?) => boolean()
        }

  @typedoc "Origin captured when opening the native multi-select file chooser for a draft."
  @type chooser_origin :: %{
          owner: String.t(),
          buffer: pid(),
          mark: String.t(),
          mode: :insert | :normal
        }

  @typedoc "Display-only metadata retained for a pending text snapshot so raw file text is never stored in pending receipts."
  @type text_meta :: {DraftSnapshot.source_kind(), String.t(), String.t(), non_neg_integer()}

  @typedoc "A text snapshot batch waiting for the session to store its copies."
  @type pending_texts :: %{
          buffer: pid(),
          mark: String.t(),
          mode: :insert | :normal,
          snapshots: [text_meta(), ...],
          drop: drop()
        }

  @typedoc "A text snapshot batch held while another draft write is in flight."
  @type held_texts :: {attempt(), [DraftAttachment.text_snapshot(), ...]}

  @typedoc "A paste or drop being read: whose composer, where the markers go and what was pasted. `drop` is nil for a paste."
  @type attempt :: %{
          optional(:history_paste) => PromptBuffer.history_paste_target() | nil,
          owner: String.t(),
          buffer: pid(),
          mark: String.t(),
          text: String.t(),
          paths: [String.t(), ...],
          mode: :insert | :normal,
          drop: drop() | nil
        }

  @typedoc "One file the session is storing, with the number it gets if the store succeeds."
  @type file :: %{
          required(:object_id) => DraftImages.object_id(),
          required(:number) => pos_integer(),
          required(:path) => String.t(),
          required(:media_type) => String.t(),
          required(:byte_size) => non_neg_integer(),
          optional(:original_byte_size) => non_neg_integer(),
          optional(:original_dimensions) => ImageInput.dimensions(),
          optional(:prepared_dimensions) => ImageInput.dimensions(),
          optional(:resized?) => boolean()
        }

  @typedoc "An attach waiting for the session's answer."
  @type pending :: %{
          buffer: pid(),
          mark: String.t(),
          mode: :insert | :normal,
          files: [file(), ...],
          drop: drop() | nil
        }

  @typedoc "Why the session did not store images."
  @type not_attached_reason ::
          :not_saved | :private | :not_ready | :exhausted | :disconnected | :read_only

  @typedoc "How an attach the session answered ended, with the drop it answers, if any."
  @type outcome ::
          {:images_attached, [file(), ...], drop() | nil}
          | {:images_not_attached, [%{path: String.t()}, ...], not_attached_reason(),
             drop() | nil}
          | {:texts_attached, [DraftAttachment.text_snapshot() | text_meta(), ...], drop()}
          | {:texts_not_attached, [DraftAttachment.text_snapshot() | text_meta(), ...],
             not_attached_reason(), drop()}

  @skip_reason "only PNG, JPEG, GIF or WebP images and UTF-8 text files up to 32 KiB can be attached"
  @unsupported_image_reason "only PNG, JPEG, GIF or WebP images can be attached"

  @typedoc "What a mixed file drop or chooser worker read for one path."
  @type mixed_entry ::
          {:image, String.t(), {:ok, ImageInput.image()} | {:error, ImageInput.refusal()}}
          | {:text, String.t(),
             {:ok, DraftAttachment.text_snapshot()}
             | {:error, DraftAttachment.text_file_refusal()}}
          | {:skip, String.t(), String.t()}

  @typedoc "What the worker found for each path, in paste order, or `:unread` when it could not run."
  @type read_result ::
          [{String.t(), {:ok, ImageInput.image()} | {:error, ImageInput.refusal()}}]
          | {:mixed, [mixed_entry()]}
          | :unread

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
      mark = new_mark()
      :ok = Buffer.set_local_mark_at(buffer, mark, insert_position(buffer, mode))

      read_off_editor(state, %{
        owner: owner,
        buffer: buffer,
        mark: mark,
        text: text,
        paths: paths,
        mode: mode,
        drop: nil,
        history_paste: history_paste_target(state.workspace.agent_ui.panel, mode)
      })

      {:ok, state}
    else
      _not_images -> :not_images
    end
  end

  @doc """
  Starts attaching supported images and eligible UTF-8 text files among dropped files at a composer position, or at the composer's cursor.

  Supported image files (PNG, JPEG, GIF, WebP) become numbered inline markers; eligible UTF-8 text files (up to 32 KiB, non-empty, no NUL bytes) become saved Text snapshots; every other file is skipped with its reason. When the view is read-only or there is no composer to attach to, the drop is answered as refused straight away without changing focus or mode.
  """
  @spec drop(State.t(), non_neg_integer(), [String.t(), ...], Buffer.position() | :cursor) ::
          State.t()
  def drop(%State{} = state, drop_id, [_ | _] = paths, at) when is_integer(drop_id) do
    drop = %{id: drop_id, skipped: [], source: :files}

    case SessionsSidebarWorkflow.read_only_peek_notice(state) do
      {:read_only, message} ->
        refuse_read_only_peek(state, paths, drop, message)

      :writable ->
        start_file_drop(state, paths, drop, at)
    end
  end

  @doc """
  Opens the platform-native multi-select file chooser bound to the active Agent composer.

  Validates that the composer is live, writable, and connected before requesting the dialog. The initiating conversation id, buffer, mark, and editing mode are captured so a chat switch while the chooser is open can never attach files to a different draft.
  """
  @spec choose_files(State.t()) :: State.t()
  def choose_files(%State{} = state) do
    cond do
      match?({:read_only, _}, SessionsSidebarWorkflow.read_only_peek_notice(state)) ->
        {:read_only, message} = SessionsSidebarWorkflow.read_only_peek_notice(state)
        state |> Notifications.conversation_read_only(message) |> NoticeWorkflow.publish(message)

      RemoteHosts.disconnected(state) != nil ->
        NoticeWorkflow.publish(
          state,
          "Reconnect to the remote conversation before attaching files."
        )

      true ->
        open_file_chooser(state)
    end
  end

  @spec open_file_chooser(State.t()) :: State.t()
  defp open_file_chooser(state) do
    with %UIState{panel: %{prompt_buffer: buffer}} when is_pid(buffer) <-
           state.workspace.agent_ui,
         owner when is_binary(owner) <- DraftWorkflow.front_owner(state),
         {:ok, mark} <- mark_drop_point(buffer, :cursor) do
      mode = if Minga.Editing.mode(state) == :insert, do: :insert, else: :normal
      origin = %{owner: owner, buffer: buffer, mark: mark, mode: mode}
      suggested_dir = chooser_initial_directory(state, owner)

      case BufferManagement.request_attach_files_dialog(state, origin, suggested_dir) do
        {:ok, next_state} ->
          next_state

        {:error, next_state} ->
          _ = take_mark(buffer, mark)
          next_state
      end
    else
      :read_only ->
        NoticeWorkflow.publish(state, "The composer is read-only.")

      _no_composer ->
        NoticeWorkflow.publish(state, "Open an Agent conversation before attaching files.")
    end
  end

  @spec chooser_initial_directory(State.t(), String.t()) :: String.t()
  defp chooser_initial_directory(state, owner) do
    case Conversations.fetch(state, owner) do
      {:ok, %{working_folder: {kind, dir}}}
      when kind in [:project, :folder] and is_binary(dir) and dir != "" ->
        dir

      _ ->
        ""
    end
  end

  @doc """
  Completes a native file chooser request opened by `choose_files/1`.

  Cancelling deletes the reserved mark and leaves the draft, focus, caret, and mode untouched. Choosing files validates the initiating conversation is still present, writable, and connected, then reads and attaches all supported items to `origin.owner` (never to a different chat).
  """
  @spec finish_file_dialog(State.t(), chooser_origin(), :cancel | {:open, [String.t()]}) ::
          State.t()
  def finish_file_dialog(%State{} = state, %{buffer: buffer, mark: mark}, :cancel) do
    _ = take_mark(buffer, mark)
    state
  end

  def finish_file_dialog(%State{} = state, %{owner: owner, buffer: buffer, mark: mark} = origin, {
        :open,
        [_ | _] = paths
      }) do
    cond do
      Conversations.fetch(state, owner) == :error ->
        _ = take_mark(buffer, mark)
        refuse_chooser_paths(state, paths, "the original conversation was closed")

      state.last_conversation == owner and
          match?({:read_only, _}, SessionsSidebarWorkflow.read_only_peek_notice(state)) ->
        _ = take_mark(buffer, mark)
        {:read_only, message} = SessionsSidebarWorkflow.read_only_peek_notice(state)
        refuse_chooser_paths(state, paths, message)

      state.last_conversation == owner and RemoteHosts.disconnected(state) != nil ->
        _ = take_mark(buffer, mark)

        refuse_chooser_paths(
          state,
          paths,
          "the remote conversation is disconnected. Reconnect and try again"
        )

      not buffer_writable?(buffer) ->
        _ = take_mark(buffer, mark)
        refuse_chooser_paths(state, paths, "the composer is read-only or no longer available")

      true ->
        attempt = %{
          owner: owner,
          buffer: buffer,
          mark: mark,
          text: "",
          paths: paths,
          mode: origin.mode,
          drop: %{id: nil, skipped: [], source: :files, chooser?: true}
        }

        read_mixed_off_editor(state, attempt)
        state
    end
  end

  def finish_file_dialog(%State{} = state, %{buffer: buffer, mark: mark}, {:open, []}) do
    _ = take_mark(buffer, mark)
    state
  end

  @spec buffer_writable?(pid()) :: boolean()
  defp buffer_writable?(buffer) when is_pid(buffer) do
    not Buffer.read_only?(buffer)
  catch
    :exit, _reason -> false
  end

  @spec refuse_chooser_paths(State.t(), [String.t()], String.t()) :: State.t()
  defp refuse_chooser_paths(state, paths, reason) do
    Enum.each(paths, fn path ->
      Minga.Log.message(:warning, :agent, "Not attached: #{path}, because #{reason}")
    end)

    notice =
      case paths do
        [path] -> "Not attached: #{Path.basename(path)}, because #{reason}"
        _many -> "Not attached: #{length(paths)} files, because #{reason}"
      end

    NoticeWorkflow.publish(state, notice)
  end

  @spec start_file_drop(State.t(), [String.t()], drop(), Buffer.position() | :cursor) :: State.t()
  defp start_file_drop(state, paths, drop, at) do
    with %UIState{panel: %{prompt_buffer: buffer}} when is_pid(buffer) <-
           state.workspace.agent_ui,
         owner when is_binary(owner) <- DraftWorkflow.front_owner(state),
         {:ok, mark} <- mark_drop_point(buffer, draft_drop_position(state, at)) do
      read_mixed_off_editor(state, %{
        owner: owner,
        buffer: buffer,
        mark: mark,
        text: "",
        paths: paths,
        mode: if(Minga.Editing.mode(state) == :insert, do: :insert, else: :normal),
        drop: drop
      })

      state
    else
      :read_only -> report(state, {:images_not_attached, files(paths), :read_only, drop})
      _no_composer -> report(state, {:images_not_attached, files(paths), :not_ready, drop})
    end
  end

  @doc """
  Starts attaching raw image bytes dropped from another application at a composer position, or at the composer's cursor.

  The bytes are checked and prepared off the Editor process against the 25 MB raw input limit, 1568 px / 3.5 MB prepared ceiling, and PNG, JPEG, GIF, or WebP magic bytes. Read-only views and rejected drops leave focus and mode as they are.
  """
  @spec drop_data(
          State.t(),
          non_neg_integer(),
          ImageInput.drop_or_paste_payload(),
          Buffer.position() | :cursor
        ) :: State.t()
  def drop_data(
        %State{} = state,
        drop_id,
        %{media_type: media_type, suggested_name: suggested_name, source_label: source_label} =
          image_data,
        at
      )
      when is_integer(drop_id) and is_binary(media_type) and is_binary(suggested_name) and
             is_binary(source_label) and
             (is_map_key(image_data, :pending) or is_map_key(image_data, :result) or
                is_map_key(image_data, :data)) do
    display_name = ImageInput.raw_display_name(image_data)
    drop = %{id: drop_id, skipped: [], source: {:data, source_label}}

    case SessionsSidebarWorkflow.read_only_peek_notice(state) do
      {:read_only, message} ->
        refuse_read_only_peek(state, [display_name], drop, message)

      :writable ->
        start_data_drop(state, display_name, image_data, drop, at)
    end
  end

  @doc """
  Starts attaching raw or already-prepared image bytes pasted from the system clipboard into the composer at its cursor.

  Follows the same preparation and refusal path as `drop_data/4`, without sending a `gui_drop_result` acknowledgement.
  """
  @spec paste_data(State.t(), ImageInput.drop_or_paste_payload()) :: State.t()
  def paste_data(
        %State{} = state,
        %{media_type: media_type, suggested_name: suggested_name, source_label: source_label} =
          image_data
      )
      when is_binary(media_type) and is_binary(suggested_name) and is_binary(source_label) and
             (is_map_key(image_data, :result) or is_map_key(image_data, :data)) do
    display_name = ImageInput.raw_display_name(image_data)

    drop =
      if source_label == "", do: nil, else: %{id: nil, skipped: [], source: {:data, source_label}}

    case SessionsSidebarWorkflow.read_only_peek_notice(state) do
      {:read_only, message} ->
        refuse_read_only_peek(state, [display_name], drop, message)

      :writable ->
        start_data_drop(state, display_name, image_data, drop, :cursor)
    end
  end

  @doc "Refuses an oversized image-only clipboard paste whose byte count exceeded 25 MB before decoding."
  @spec refuse_pasted_too_large(State.t(), non_neg_integer()) :: State.t()
  def refuse_pasted_too_large(%State{} = state, size) when is_integer(size) and size > 0 do
    notice = ImageInput.refusal_message("image", {:too_large, size, ImageInput.max_raw_bytes()})
    Minga.Log.message(:warning, :agent, notice)
    NoticeWorkflow.publish(state, notice)
  end

  @doc "Refuses an image-only clipboard paste with the specific preflight dimension or memory reason."
  @spec refuse_pasted_reason(State.t(), String.t()) :: State.t()
  def refuse_pasted_reason(%State{} = state, reason) when is_binary(reason) do
    notice = ImageInput.refusal_message("image", {:unreadable, reason})
    Minga.Log.message(:warning, :agent, notice)
    NoticeWorkflow.publish(state, notice)
  end

  @spec start_data_drop(
          State.t(),
          String.t(),
          ImageInput.drop_or_paste_payload(),
          drop() | nil,
          Buffer.position() | :cursor
        ) :: State.t()
  defp start_data_drop(state, display_name, image_data, drop, at) do
    mode = if(Minga.Editing.mode(state) == :insert, do: :insert, else: :normal)

    with %UIState{panel: %{prompt_buffer: buffer}} when is_pid(buffer) <-
           state.workspace.agent_ui,
         owner when is_binary(owner) <- DraftWorkflow.front_owner(state),
         position = resolve_data_position(state, buffer, mode, drop, at),
         {:ok, mark} <- mark_drop_point(buffer, position) do
      attempt = %{
        owner: owner,
        buffer: buffer,
        mark: mark,
        text: "",
        paths: [display_name],
        mode: mode,
        drop: drop
      }

      case image_data do
        %{ref: ref, pending: true} when is_reference(ref) ->
          State.put_pending_data_drop(state, ref, attempt)

        %{result: result} ->
          read(state, attempt, [{display_name, result}])

        %{data: _} ->
          validate_data_off_editor(state, attempt, display_name, image_data)
          state
      end
    else
      :read_only ->
        report(state, {:images_not_attached, [%{path: display_name}], :read_only, drop})

      _no_composer ->
        report(state, {:images_not_attached, [%{path: display_name}], :not_ready, drop})
    end
  end

  @spec refuse_read_only_peek(State.t(), [String.t()], drop() | nil, String.t()) :: State.t()
  defp refuse_read_only_peek(state, paths, drop, message) do
    Enum.each(paths, fn path ->
      Minga.Log.message(
        :warning,
        :agent,
        "Not attached: #{log_name(path, drop)}, because #{message}"
      )
    end)

    state = if drop, do: answer(state, drop, :refused, message), else: state

    state
    |> Notifications.conversation_read_only(message)
    |> NoticeWorkflow.publish(message)
  end

  # A pointer position in the history preview has no corresponding position in the draft.
  @spec draft_drop_position(State.t(), Buffer.position() | :cursor) :: Buffer.position() | :cursor
  defp draft_drop_position(
         %State{workspace: %{agent_ui: %{panel: %{history_preview: preview}}}},
         _at
       )
       when is_pid(preview),
       do: :cursor

  defp draft_drop_position(_state, at), do: at

  @spec resolve_data_position(
          State.t(),
          pid(),
          :insert | :normal,
          drop() | nil,
          Buffer.position() | :cursor
        ) :: Buffer.position() | :cursor
  defp resolve_data_position(state, buffer, mode, drop, at) do
    case {draft_drop_position(state, at), drop} do
      {:cursor, nil} -> insert_position(buffer, mode)
      {:cursor, %{id: nil}} -> insert_position(buffer, mode)
      {resolved, _drop} -> resolved
    end
  end

  @spec mark_drop_point(pid(), Buffer.position() | :cursor) ::
          {:ok, String.t()} | :read_only | :gone
  defp mark_drop_point(buffer, at) do
    if Buffer.read_only?(buffer) do
      :read_only
    else
      mark = new_mark()
      position = if at == :cursor, do: Buffer.cursor(buffer), else: at
      :ok = Buffer.set_local_mark_at(buffer, mark, position)
      {:ok, mark}
    end
  catch
    :exit, _reason -> :gone
  end

  @spec new_mark() :: String.t()
  defp new_mark, do: "image-attach:" <> Integer.to_string(System.unique_integer([:positive]))

  @spec files([String.t()]) :: [%{path: String.t()}]
  defp files(paths), do: Enum.map(paths, &%{path: &1})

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

  @spec history_paste_target(UIState.Panel.t(), :insert | :normal) ::
          PromptBuffer.history_paste_target() | nil
  defp history_paste_target(%{history_preview: preview, history_selection: selection}, mode)
       when is_pid(preview),
       do: {selection, Buffer.file_sync_revision(preview), insert_position(preview, mode)}

  defp history_paste_target(_panel, _mode), do: nil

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

  @spec read_mixed_off_editor(State.t(), attempt()) :: :ok
  defp read_mixed_off_editor(%State{effect_scheduler: scheduler}, attempt)
       when scheduler != nil do
    editor = self()

    read = fn ->
      send(editor, {:composer_images_read, attempt, read_mixed_files(attempt.paths)})
    end

    case Task.Supervisor.start_child(EffectScheduler.task_supervisor(scheduler), read) do
      {:ok, _worker} -> :ok
      {:error, _reason} -> send(editor, {:composer_images_read, attempt, :unread})
    end

    :ok
  end

  # Bare test editors have no scheduler; the read happens here.
  defp read_mixed_off_editor(%State{}, attempt) do
    send(self(), {:composer_images_read, attempt, read_mixed_files(attempt.paths)})
    :ok
  end

  @spec read_mixed_files([String.t()]) :: read_result()
  defp read_mixed_files(paths) do
    entries =
      Enum.map(paths, fn path ->
        cond do
          ImageInput.image_path?(path) ->
            {:image, path, ImageInput.read(path)}

          ImageInput.image_like_path?(path) ->
            {:skip, path, @unsupported_image_reason}

          true ->
            {:text, path, DraftAttachment.read_text_file(path)}
        end
      end)

    {:mixed, entries}
  rescue
    _error -> :unread
  end

  @spec validate_data_off_editor(
          State.t(),
          attempt(),
          String.t(),
          ProtocolGUI.dropped_image_data()
        ) :: :ok
  defp validate_data_off_editor(
         %State{effect_scheduler: scheduler},
         attempt,
         display_name,
         image_data
       )
       when scheduler != nil do
    editor = self()

    validate = fn ->
      send(editor, {:composer_images_read, attempt, validate_raw_image(display_name, image_data)})
    end

    case Task.Supervisor.start_child(EffectScheduler.task_supervisor(scheduler), validate) do
      {:ok, _worker} -> :ok
      {:error, _reason} -> send(editor, {:composer_images_read, attempt, :unread})
    end

    :ok
  end

  # Bare test editors have no scheduler; validation happens here.
  defp validate_data_off_editor(%State{}, attempt, display_name, image_data) do
    send(self(), {:composer_images_read, attempt, validate_raw_image(display_name, image_data)})
    :ok
  end

  @spec validate_raw_image(String.t(), ProtocolGUI.dropped_image_data()) :: read_result()
  defp validate_raw_image(display_name, %{
         media_type: media_type,
         suggested_name: suggested_name,
         data: data
       }) do
    result =
      ImageInput.from_bytes(data, suggested_name: suggested_name, media_type: media_type)

    [{display_name, result}]
  rescue
    _error -> :unread
  end

  @doc """
  Settles a raw image drop whose buffer mark was reserved before off-Editor preparation ran.

  Delegates unknown `ref` values to `Launchpad.data_prepared/3` in case the drop targeted Home.
  """
  @spec data_prepared(State.t(), reference(), ImageInput.prepared_payload()) :: State.t()
  def data_prepared(
        %State{} = state,
        ref,
        %{display_name: display_name, result: result} = payload
      )
      when is_reference(ref) do
    case State.take_pending_data_drop(state, ref) do
      {:ok, attempt, next_state} ->
        read(next_state, attempt, [{display_name, result}])

      :none ->
        MingaEditor.Commands.Launchpad.data_prepared(state, ref, payload)
    end
  end

  @doc "Takes the worker's answer for a paste, drop, or chooser and attaches, refuses, or pastes the text as typed."
  @spec read(State.t(), attempt(), read_result()) :: State.t()
  def read(state, attempt, :unread) do
    files = Enum.map(attempt.paths, &{&1, {:error, {:unreadable, "it could not be read"}}})
    refuse(state, attempt, files)
  end

  def read(state, %{drop: %{source: :files} = drop} = attempt, {:mixed, entries}) do
    {images, texts, skip_reasons} = partition_mixed_entries(entries)
    skipped_paths = Enum.map(skip_reasons, &elem(&1, 0))

    cond do
      images == [] and texts == [] ->
        _ = take_mark(attempt.buffer, attempt.mark)
        skip_all_reasons(state, drop, skip_reasons)

      images != [] ->
        next_drop =
          drop
          |> Map.put(:skipped, skipped_paths)
          |> Map.put(:skip_reasons, skip_reasons)
          |> maybe_put_follow_up_texts(texts, attempt.owner)

        DraftWorkflow.attach_images(state, attempt.owner, images, %{attempt | drop: next_drop})

      true ->
        _ = take_mark(attempt.buffer, attempt.mark)

        next_drop =
          drop
          |> Map.put(:skipped, skipped_paths)
          |> Map.put(:skip_reasons, skip_reasons)

        DraftWorkflow.attach_texts(state, attempt.owner, texts, %{attempt | drop: next_drop})
    end
  end

  def read(state, attempt, results) do
    cond do
      attempt.drop == nil and Enum.any?(results, &match?({_path, {:error, :not_found}}, &1)) ->
        paste_as_text(state, attempt)

      Enum.any?(results, &match?({_path, {:error, _reason}}, &1)) ->
        refuse(state, attempt, results)

      true ->
        images = for {_path, {:ok, image}} <- results, do: image
        DraftWorkflow.attach_images(state, attempt.owner, images, attempt)
    end
  end

  @spec partition_mixed_entries([mixed_entry()]) ::
          {[ImageInput.image()], [DraftAttachment.text_snapshot()], [{String.t(), String.t()}]}
  defp partition_mixed_entries(entries) do
    {images, texts, skips} =
      Enum.reduce(entries, {[], [], []}, fn
        {:image, _path, {:ok, image}}, {imgs, txts, skps} ->
          {[image | imgs], txts, skps}

        {:image, path, {:error, reason}}, {imgs, txts, skps} ->
          {imgs, txts, [{path, image_refusal_reason(path, reason)} | skps]}

        {:text, _path, {:ok, snapshot}}, {imgs, txts, skps} ->
          {imgs, [snapshot | txts], skps}

        {:text, path, {:error, reason}}, {imgs, txts, skps} ->
          {imgs, txts, [{path, DraftAttachment.text_file_refusal_reason(reason)} | skps]}

        {:skip, path, reason}, {imgs, txts, skps} ->
          {imgs, txts, [{path, reason} | skps]}
      end)

    {Enum.reverse(images), Enum.reverse(texts), Enum.reverse(skips)}
  end

  @spec image_refusal_reason(String.t(), ImageInput.refusal()) :: String.t()
  defp image_refusal_reason(path, reason) do
    prefix = "Not attached: #{Path.basename(path)}"
    msg = ImageInput.refusal_message(Path.basename(path), reason)

    cond do
      String.starts_with?(msg, prefix <> ", because ") ->
        String.replace_prefix(msg, prefix <> ", because ", "")

      String.starts_with?(msg, prefix <> " ") ->
        String.replace_prefix(msg, prefix <> " ", "")

      true ->
        msg
    end
  end

  @spec maybe_put_follow_up_texts(drop(), [DraftAttachment.text_snapshot()], String.t()) :: drop()
  defp maybe_put_follow_up_texts(drop, [], _owner), do: drop

  defp maybe_put_follow_up_texts(drop, texts, owner),
    do: drop |> Map.put(:follow_up_texts, texts) |> Map.put(:follow_up_owner, owner)

  @spec skip_all_reasons(State.t(), drop(), [{String.t(), String.t()}]) :: State.t()
  defp skip_all_reasons(state, drop, skip_reasons) do
    record_skip_reasons(skip_reasons)

    notice =
      case skip_reasons do
        [{path, reason}] -> "Not attached: #{Path.basename(path)}, because #{reason}"
        many -> "Not attached: #{length(many)} files · #{format_skip_reasons(many)}"
      end

    state |> answer(drop, :refused, notice) |> NoticeWorkflow.publish(notice)
  end

  # A path that names no file means this was typed or copied text, not a drop.
  @spec paste_as_text(State.t(), attempt()) :: State.t()
  defp paste_as_text(state, %{
         buffer: buffer,
         mark: mark,
         text: text,
         history_paste: {_, _, _} = target
       }) do
    case take_mark(buffer, mark) do
      {:ok, _position} ->
        ui = PromptBuffer.insert_history_paste(state.workspace.agent_ui, target, text)
        Workflow.install_agent_ui(state, ui)

      :unset ->
        state
    end
  end

  defp paste_as_text(state, %{buffer: buffer, mark: mark, text: text}) do
    case take_mark(buffer, mark) do
      {:ok, position} ->
        if front_buffer?(state, buffer) and Buffer.cursor(buffer) == position,
          do:
            Workflow.install_agent_ui(
              state,
              PromptBuffer.insert_paste(state.workspace.agent_ui, text)
            ),
          else:
            insert_pasted(
              buffer,
              position,
              text |> DraftImages.strip() |> MingaAgent.DraftFileMentions.strip(),
              state
            )

      :unset ->
        state
    end
  catch
    :exit, _reason -> state
  end

  @spec front_buffer?(State.t(), pid()) :: boolean()
  defp front_buffer?(
         %{workspace: %{agent_ui: %UIState{panel: panel}}},
         buffer
       ),
       do: MingaEditor.Agent.UIState.Panel.input_buffer(panel) == buffer

  defp front_buffer?(_state, _buffer), do: false

  @spec insert_pasted(pid(), Buffer.position(), String.t(), State.t()) :: State.t()
  defp insert_pasted(buffer, position, text, state) do
    _ = insert_at(buffer, position, text)
    state
  end

  @spec refuse(State.t(), attempt(), [
          {String.t(), {:ok, ImageInput.image()} | {:error, ImageInput.refusal()}}
        ]) ::
          State.t()
  defp refuse(state, %{buffer: buffer, mark: mark, drop: drop}, results) do
    _ = take_mark(buffer, mark)
    gesture = if drop && drop.id != nil, do: "drop", else: "paste"

    Enum.each(results, fn
      {path, {:error, reason}} ->
        Minga.Log.message(
          :warning,
          :agent,
          ImageInput.refusal_message(log_name(path, drop), reason)
        )

      {path, {:ok, _image}} ->
        Minga.Log.message(
          :warning,
          :agent,
          "Not attached: #{log_name(path, drop)}, because another file in the same #{gesture} could not be attached"
        )
    end)

    if drop, do: record_skipped(drop.skipped)
    {path, {:error, reason}} = Enum.find(results, &match?({_path, {:error, _}}, &1))
    notice = ImageInput.refusal_message(Path.basename(path), reason)

    state = if drop, do: answer(state, drop, :refused, notice), else: state
    NoticeWorkflow.publish(state, notice)
  end

  @typedoc "An attach held until the draft's current write finishes: the paste and its read files."
  @type held :: {attempt(), read_result()}

  @doc "Builds the held record for images read and checked but not yet stored."
  @spec held(attempt(), [MingaAgent.ImageInput.image(), ...]) :: held()
  def held(attempt, images), do: {attempt, for(image <- images, do: {image.path, {:ok, image}})}

  @doc "Builds the record kept while the session stores the images."
  @spec pending(attempt(), [file(), ...]) :: pending()
  def pending(attempt, files),
    do: %{
      buffer: attempt.buffer,
      mark: attempt.mark,
      mode: attempt.mode,
      files: files,
      drop: attempt.drop
    }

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
    {{:images_attached, pending.files, pending.drop}, ui}
  end

  defp settle_pending(ui, pending, _outcome, _result) do
    _ = take_mark(pending.buffer, pending.mark)
    {{:images_not_attached, pending.files, :not_saved, pending.drop}, ui}
  end

  # The markers go in as one edit, so one undo takes them all out. Drops use the
  # full drop spacing rules (end of draft gets a space; whitespace is reused; line
  # breaks and punctuation get no space; adjacent word text gets a separator).
  # Pastes keep their original whitespace-only rule.
  @spec place_markers(pending(), [DraftImages.object_id()]) :: :ok
  defp place_markers(%{buffer: buffer, mark: mark, mode: mode, drop: drop}, object_ids) do
    with {:ok, {line, col} = position} <- take_mark(buffer, mark) do
      [line_text] = Buffer.lines(buffer, line, 1)
      after_mark = binary_part(line_text, col, byte_size(line_text) - col)
      space = trailing_space(buffer, line, after_mark, drop)
      text = Enum.map_join(object_ids, &DraftImages.marker/1) <> space

      if mode == :insert and Buffer.cursor(buffer) == position do
        :ok = Buffer.break_undo_coalescing(buffer)
        :ok = Buffer.insert_text(buffer, text)
        :ok = Buffer.break_undo_coalescing(buffer)
      else
        insert_at(buffer, position, text)
      end
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  @spec trailing_space(pid(), non_neg_integer(), String.t(), drop() | nil) :: String.t()
  defp trailing_space(_buffer, _line, after_mark, drop) when drop == nil or drop.id == nil do
    if String.match?(after_mark, ~r/\A\s/u), do: "", else: " "
  end

  defp trailing_space(buffer, line, "", _drop) do
    if line + 1 < Buffer.line_count(buffer), do: "", else: " "
  end

  defp trailing_space(_buffer, _line, after_mark, _drop) do
    if String.match?(after_mark, ~r/\A(?:\s|(?![@#])[\p{Po}\p{Pe}\p{Pf}\p{Pd}])/u),
      do: "",
      else: " "
  end

  # Inserts text at a position as one undo step of its own, leaving the cursor after it.
  # `Buffer.apply_edit/7` replaces an inclusive range, so it cannot insert inside a line;
  # replacing the empty byte range at the position can.
  @spec insert_at(pid(), Buffer.position(), String.t()) :: :ok | {:error, term()}
  defp insert_at(buffer, position, text) do
    snapshot = Buffer.file_sync_revision(buffer)

    case Buffer.replace_byte_range_if_snapshot(buffer, snapshot, position, 0, text) do
      {:ok, _identity} -> :ok
      {:error, _reason} = error -> error
    end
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

  @doc "Builds the held record for a text snapshot batch waiting for the draft's current write to finish."
  @spec held_texts(attempt(), [DraftAttachment.text_snapshot(), ...]) :: held_texts()
  def held_texts(attempt, snapshots), do: {attempt, snapshots}

  @doc "Builds the metadata-only record kept while the session stores a text snapshot batch."
  @spec pending_texts(attempt(), [DraftAttachment.text_snapshot(), ...]) :: pending_texts()
  def pending_texts(attempt, snapshots),
    do: %{
      buffer: attempt.buffer,
      mark: attempt.mark,
      mode: attempt.mode,
      snapshots: Enum.map(snapshots, &text_meta/1),
      drop: attempt.drop |> Map.delete(:follow_up_texts) |> Map.delete(:follow_up_owner)
    }

  @spec text_meta(DraftAttachment.text_snapshot() | text_meta()) :: text_meta()
  defp text_meta({kind, source, label, text}) when is_binary(text),
    do: {kind, source, label, byte_size(text)}

  defp text_meta({kind, source, label, size}) when is_integer(size),
    do: {kind, source, label, size}

  @doc """
  Finishes the text snapshot attach a session answer belongs to. Answers that belong to no text attach pass through unchanged.
  """
  @spec settle_texts(UIState.t(), reference(), term(), term()) :: {term(), UIState.t()}
  def settle_texts(%UIState{} = ui, ref, outcome, result) do
    case UIState.take_text_attach(ui, ref) do
      {nil, ui} -> {outcome, ui}
      {pending, ui} -> settle_pending_texts(ui, pending, outcome, result)
    end
  end

  @spec settle_pending_texts(UIState.t(), pending_texts(), term(), term()) ::
          {term(), UIState.t()}
  defp settle_pending_texts(ui, pending, outcome, _result)
       when outcome in [:attached, :texts_attached] do
    {{:texts_attached, pending.snapshots, pending.drop}, ui}
  end

  defp settle_pending_texts(ui, pending, _outcome, _result) do
    {{:texts_not_attached, pending.snapshots, :not_saved, pending.drop}, ui}
  end

  @doc """
  Focuses the composer and enters Insert mode after a successful file or image drop in a writable Vim chat.

  Leaves CUA mode, pastes, native chooser attaches, refused drops, disconnected hosts, read-only views, and open exclusive modals untouched.
  """
  @spec focus_after_drop(State.t(), outcome()) :: State.t()
  def focus_after_drop(
        %State{} = state,
        {:images_attached, _files, %{source: {:data, "clipboard"}}}
      ),
      do: state

  def focus_after_drop(
        %State{} = state,
        {:images_attached, _files, %{chooser?: true}}
      ),
      do: state

  def focus_after_drop(
        %State{} = state,
        {:texts_attached, _snapshots, %{chooser?: true}}
      ),
      do: state

  def focus_after_drop(%State{} = state, {:images_attached, _files, %{} = _drop}) do
    if focus_after_drop?(state) do
      case PromptInput.focus_composer(state) do
        {:ok, focused} -> enter_insert_if_normal(focused)
        {:error, _reason} -> state
      end
    else
      state
    end
  end

  def focus_after_drop(
        %State{} = state,
        {:texts_attached, _snapshots, %{attached_images: [_ | _]}}
      ),
      do: state

  def focus_after_drop(%State{} = state, {:texts_attached, _snapshots, %{} = _drop}) do
    if focus_after_drop?(state) do
      case PromptInput.focus_composer(state) do
        {:ok, focused} -> enter_insert_if_normal(focused)
        {:error, _reason} -> state
      end
    else
      state
    end
  end

  def focus_after_drop(%State{} = state, _outcome), do: state

  @spec focus_after_drop?(State.t()) :: boolean()
  defp focus_after_drop?(%State{} = state) do
    state.interaction.editing_model != :cua and
      FocusOwner.exclusive_modal(state) == :none and
      is_nil(RemoteHosts.disconnected(state)) and
      SessionsSidebarWorkflow.read_only_peek_notice(state) == :writable and
      writable_prompt_buffer?(state.workspace.agent_ui)
  end

  @spec writable_prompt_buffer?(UIState.t() | term()) :: boolean()
  defp writable_prompt_buffer?(%UIState{panel: %{prompt_buffer: buffer}}) when is_pid(buffer) do
    not Buffer.read_only?(buffer)
  catch
    :exit, _reason -> false
  end

  defp writable_prompt_buffer?(_ui), do: false

  @spec enter_insert_if_normal(State.t()) :: State.t()
  defp enter_insert_if_normal(%State{} = state) do
    if Minga.Editing.mode(state) == :normal do
      %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
    else
      state
    end
  end

  @doc """
  Reports how an attach the session answered ended: one `*Messages*` line per file, the modeline notice, and, for a drop, its answer to the frontend.
  """
  @spec report(State.t(), outcome()) :: State.t()
  def report(state, {:images_attached, files, drop}) do
    notice = record_attached(files, drop)

    case drop do
      nil ->
        NoticeWorkflow.publish(state, notice)

      %{skipped: skipped} ->
        record_drop_skips(drop)
        suffix = drop_skipped_suffix(drop, skipped)

        state
        |> answer(drop, :attached, attached_announcement(files) <> suffix)
        |> NoticeWorkflow.publish(notice <> suffix)
    end
  end

  def report(state, {:images_not_attached, files, reason, drop}) do
    notice = record_not_attached(files, reason, drop)

    case drop do
      nil ->
        NoticeWorkflow.publish(state, notice)

      %{} ->
        record_drop_skips(drop)
        state |> answer(drop, :refused, notice) |> NoticeWorkflow.publish(notice)
    end
  end

  def report(state, {:texts_attached, snapshots, drop}) do
    text_notice = record_texts_attached(snapshots)
    record_drop_skips(drop)
    suffix = drop_skipped_suffix(drop, drop.skipped)
    prior_images = Map.get(drop, :attached_images, [])
    failed_images_notice = Map.get(drop, :failed_images_notice)

    {announcement, notice} =
      case {prior_images, failed_images_notice} do
        {[], nil} ->
          {texts_announcement(snapshots) <> suffix, text_notice <> suffix}

        {[], failed} when is_binary(failed) ->
          combined = "#{texts_announcement(snapshots)} · #{failed}" <> suffix
          {combined, combined}

        {images, _} ->
          combined =
            "#{attached_announcement(images)} and #{texts_phrase(snapshots)}" <> suffix

          {combined, combined}
      end

    state
    |> answer(drop, :attached, announcement)
    |> NoticeWorkflow.publish(notice)
  end

  def report(state, {:texts_not_attached, snapshots, reason, drop}) do
    text_notice = record_texts_not_attached(snapshots, reason)
    record_drop_skips(drop)
    prior_images = Map.get(drop, :attached_images, [])
    failed_images_notice = Map.get(drop, :failed_images_notice)
    suffix = drop_skipped_suffix(drop, drop.skipped)

    case {prior_images, failed_images_notice} do
      {[], nil} ->
        state |> answer(drop, :refused, text_notice) |> NoticeWorkflow.publish(text_notice)

      {[], failed} when is_binary(failed) ->
        combined = "#{failed} · #{text_notice}" <> suffix
        state |> answer(drop, :refused, combined) |> NoticeWorkflow.publish(combined)

      {images, _} ->
        combined = "#{attached_announcement(images)} · #{text_notice}" <> suffix
        state |> answer(drop, :attached, combined) |> NoticeWorkflow.publish(combined)
    end
  end

  @spec log_name(String.t(), drop() | nil) :: String.t()
  defp log_name(path, %{source: {:data, source_label}}),
    do: ImageInput.raw_provenance_name(path, source_label)

  defp log_name(path, _drop), do: path

  # Every drop is answered exactly once, when its outcome is known. Clipboard
  # pastes and native chooser attaches carry `id: nil` and send no `gui_drop_result`.
  @spec answer(State.t(), drop(), :attached | :refused, String.t()) :: State.t()
  defp answer(state, %{id: nil}, _outcome, _announcement), do: state

  defp answer(state, %{id: id}, outcome, announcement) do
    :ok = MingaEditor.Frontend.send_drop_result(state.frontend, id, outcome, announcement)
    state
  end

  @spec attached_announcement([file(), ...]) :: String.t()
  defp attached_announcement([file]),
    do: "Attached #{Path.basename(file.path)} as Image #{file.number}"

  defp attached_announcement(files), do: "Attached #{length(files)} images"

  @spec texts_announcement([DraftAttachment.text_snapshot() | text_meta(), ...]) :: String.t()
  defp texts_announcement([{:file, _source, label, _text_or_size}]),
    do: "Attached #{label} as Text snapshot"

  defp texts_announcement(snapshots),
    do: "Attached #{length(snapshots)} text snapshots"

  @spec texts_phrase([DraftAttachment.text_snapshot() | text_meta(), ...]) :: String.t()
  defp texts_phrase([{:file, _source, label, _text_or_size}]), do: "#{label} as Text snapshot"
  defp texts_phrase(snapshots), do: "#{length(snapshots)} text snapshots"

  @spec drop_skipped_suffix(drop(), [String.t()]) :: String.t()
  defp drop_skipped_suffix(%{skip_reasons: [_ | _] = reasons}, _skipped),
    do: " · skipped " <> format_skip_reasons(reasons)

  defp drop_skipped_suffix(_drop, skipped), do: skipped_suffix(skipped)

  @spec format_skip_reasons([{String.t(), String.t()}]) :: String.t()
  defp format_skip_reasons(reasons) do
    Enum.map_join(reasons, ", ", fn {path, reason} ->
      "#{Path.basename(path)} (#{reason})"
    end)
  end

  @spec record_drop_skips(drop()) :: :ok
  defp record_drop_skips(%{skip_reasons: [_ | _] = reasons}), do: record_skip_reasons(reasons)
  defp record_drop_skips(%{skipped: skipped}), do: record_skipped(skipped)

  @spec record_skip_reasons([{String.t(), String.t()}]) :: :ok
  defp record_skip_reasons(reasons) do
    Enum.each(reasons, fn {path, reason} ->
      Minga.Log.message(:warning, :agent, "Not attached: #{path}, because #{reason}")
    end)
  end

  @spec record_texts_attached([DraftAttachment.text_snapshot() | text_meta(), ...]) :: String.t()
  defp record_texts_attached(snapshots) do
    Enum.each(snapshots, fn entry ->
      {_kind, source, _label, size} = text_meta(entry)

      Minga.Log.message(
        :info,
        :agent,
        "Attached #{source} as Text snapshot · #{size} bytes"
      )
    end)

    texts_announcement(snapshots)
  end

  @spec record_texts_not_attached(
          [DraftAttachment.text_snapshot() | text_meta(), ...],
          not_attached_reason()
        ) :: String.t()
  defp record_texts_not_attached(snapshots, reason) do
    why = not_attached_reason(reason)

    Enum.each(snapshots, fn {_kind, source, _label, _text} ->
      Minga.Log.message(:warning, :agent, "Not attached: #{source}, because #{why}")
    end)

    case snapshots do
      [{_kind, _source, label, _text}] -> "Not attached: #{label}, because #{why}"
      _many -> "Not attached: #{length(snapshots)} text snapshots, because #{why}"
    end
  end

  @spec skipped_suffix([String.t()]) :: String.t()
  defp skipped_suffix([]), do: ""

  defp skipped_suffix(skipped),
    do: " · skipped " <> Enum.map_join(skipped, ", ", &Path.basename/1)

  @spec record_skipped([String.t()]) :: :ok
  defp record_skipped(skipped) do
    Enum.each(skipped, fn path ->
      Minga.Log.message(:warning, :agent, "Not attached: #{path}, because #{@skip_reason}")
    end)
  end

  @doc "Logs one `*Messages*` info line per attached image and returns the summary notice."
  @spec record_attached_images([file(), ...], drop() | nil) :: String.t()
  def record_attached_images(files, drop), do: record_attached(files, drop)

  @doc "Logs one `*Messages*` warning line per refused image and returns the summary notice."
  @spec record_not_attached_images(
          [%{path: String.t()}, ...],
          not_attached_reason(),
          drop() | nil
        ) ::
          String.t()
  def record_not_attached_images(files, reason, drop),
    do: record_not_attached(files, reason, drop)

  @spec record_attached([file(), ...], drop() | nil) :: String.t()
  defp record_attached(files, drop) do
    Enum.each(files, fn file ->
      Minga.Log.message(
        :info,
        :agent,
        "Attached #{log_name(file.path, drop)} as Image #{file.number} · #{ImageInput.attachment_details(file)}"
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

  @spec record_not_attached([%{path: String.t()}, ...], not_attached_reason(), drop() | nil) ::
          String.t()
  defp record_not_attached(files, reason, drop) do
    why = not_attached_reason(reason)

    Enum.each(files, fn file ->
      Minga.Log.message(
        :warning,
        :agent,
        "Not attached: #{log_name(file.path, drop)}, because #{why}"
      )
    end)

    case files do
      [file] -> "Not attached: #{Path.basename(file.path)}, because #{why}"
      _many -> "Not attached: #{length(files)} images, because #{why}"
    end
  end

  @spec not_attached_reason(not_attached_reason()) :: String.t()
  defp not_attached_reason(:not_saved), do: "the draft could not be saved. Try again"
  defp not_attached_reason(:private), do: "images cannot be attached to credential input"

  defp not_attached_reason(:exhausted),
    do: "this conversation has attached as many images as it can. Start a new conversation"

  defp not_attached_reason(:not_ready),
    do: "the composer is not ready to save attachments. Try again in a moment"

  defp not_attached_reason(:disconnected),
    do: "the remote conversation is disconnected. Reconnect and try again"

  defp not_attached_reason(:read_only),
    do: "the composer is read-only"
end
