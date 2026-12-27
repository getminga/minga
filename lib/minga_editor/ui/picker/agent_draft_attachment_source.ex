defmodule MingaEditor.UI.Picker.AgentDraftAttachmentSource do
  @moduledoc "Inspects and removes immutable attachments from the current Agent draft."

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Core.Unicode
  alias MingaAgent.{DraftAttachment, DraftImages, DraftSnapshot, Session}
  alias MingaAgent.Tool.Output.Reference
  alias MingaEditor.Agent.{DraftSave, DraftWorkflow, InlineObjects, PromptBuffer}
  alias MingaEditor.PickerUI
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{Context, Item, Source}
  alias MingaEditor.UI.Prompt.NewTask
  alias MingaEditor.Agent.SelectionAttachment

  @typep origin :: {Conversation.id(), DraftSave.target()} | {:new_task, reference()}
  @typep identity :: DraftAttachment.identity() | reference()
  @typep page :: {identity(), non_neg_integer(), [non_neg_integer()]}
  # Keep the whole page visible in the stacked terminal picker's one-row preview.
  @row_cells 16
  @min_terminal_cols 24
  @min_terminal_rows 8

  @doc "Opens the attachment inspector without changing prompt editing state."
  @spec open(State.t()) :: State.t()
  def open(
        %State{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: %{kind: :new_task}}}}}} =
          state
      ) do
    {origin, attachments} = NewTask.origin(state)
    PickerUI.open(state, __MODULE__, %{origin: origin, attachments: attachments})
  end

  def open(
        %State{
          workspace: %{
            agent_ui: %{
              connection: %{target: %{session: session, session_id: record}},
              draft_save: %DraftSave{
                target: {previous, record},
                request: request
              }
            }
          }
        } = state
      )
      when node(session) != node() and
             node(session) == node(previous) and
             ((session == previous and request == :attachment_review_required) or
                (is_tuple(request) and elem(request, 0) == :submission_unconfirmed)),
      do: DraftWorkflow.after_reopen(state, session, record)

  def open(state) do
    case current_origin(state) do
      {origin, attachments} ->
        images = live_composer_images(state)

        PickerUI.open(state, __MODULE__, %{
          origin: origin,
          attachments: attachments,
          images: images
        })

      nil ->
        case live_composer_images(state) do
          [] ->
            NoticeWorkflow.publish(
              state,
              "Open a saved Agent composer to inspect draft attachments."
            )

          images ->
            PickerUI.open(state, __MODULE__, %{
              origin: :composer_images,
              attachments: [],
              images: images
            })
        end
    end
  end

  @doc "Closes an inspector when its original draft is no longer active."
  @spec dismiss_if_stale(State.t()) :: State.t()
  def dismiss_if_stale(
        %State{
          shell_runtime: %{
            state: %{
              modal:
                {:picker,
                 %{picker_ui: %{source: __MODULE__, context: %{origin: :composer_images}}}}
            }
          }
        } = state
      ) do
    if live_composer_images(state) == [], do: PickerUI.close(state), else: state
  end

  def dismiss_if_stale(
        %State{
          shell_runtime: %{
            state: %{
              modal: {:picker, %{picker_ui: %{source: __MODULE__, context: %{origin: origin}}}}
            }
          }
        } = state
      ) do
    case current_origin(state) do
      {^origin, _attachments} -> state
      _changed -> PickerUI.close(state)
    end
  end

  def dismiss_if_stale(state), do: state

  @impl true
  @spec title() :: String.t()
  def title, do: "Draft attachments"

  @impl true
  @spec async?() :: boolean()
  def async?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(_context), do: []

  @impl true
  @spec gui_preview?() :: boolean()
  def gui_preview?, do: true

  @impl true
  @spec async_fetch(Context.t()) :: {:ok, [Item.t()], Source.fetch_meta()} | {:error, String.t()}
  def async_fetch(%Context{
        picker_ui: %{context: %{origin: {:new_task, _} = origin, attachments: attachments}}
      }) do
    items =
      for {identity, {kind, source, label, text}} <- attachments do
        %Item{
          id: {:page, origin, {identity, 0, []}},
          label: "#{DraftAttachment.snapshot_label(kind)}: #{literal(label)}",
          description: "#{byte_size(text)} bytes · #{literal(source)}"
        }
      end

    {:ok,
     items ++
       [
         %Item{id: {:add_file, origin}, label: "Attach project file…"},
         %Item{id: {:add_buffer, origin}, label: "Attach current buffer"},
         %Item{id: {:add_diagnostics, origin}, label: "Attach current diagnostics"}
       ], %{status: "Choose context to add or inspect."}}
  end

  def async_fetch(%Context{
        picker_ui: %{context: %{origin: origin, attachments: attachments} = ctx}
      }) do
    image_items =
      for {object_id, image} <- Map.get(ctx, :images, []) do
        %Item{
          id: {:image, object_id},
          label: "Image #{image.number} · #{literal(Path.basename(image.name))}",
          description:
            "#{image_format_label(image.media_type)} · #{image_size_label(image.byte_size)}"
        }
      end

    snapshot_items =
      for {kind, _source, label, revision, {:snapshot, %Reference{bytes: bytes, token: token}}} <-
            attachments do
        identity = {token, revision}

        %Item{
          id: {:page, origin, {identity, 0, []}},
          label: literal(label),
          description: "#{DraftAttachment.snapshot_label(kind)} · #{bytes} bytes"
        }
      end

    items = image_items ++ snapshot_items

    if origin == :composer_images do
      {:ok, items, %{status: "Choose an attached image to open or remove."}}
    else
      add_file = %Item{id: {:add_file, origin}, label: "Attach project file…"}

      {:ok, List.insert_at(items, -1, add_file),
       %{status: "Add a project file or choose a snapshot or image."}}
    end
  end

  def async_fetch(%Context{
        picker_ui: %{
          context: %{
            origin: origin,
            page: {identity, offset, previous},
            fetch: fetch
          }
        }
      }) do
    case fetch.() do
      {:ok, {kind, _source, label, _revision, _capture}, text} when offset <= byte_size(text) ->
        tail = binary_part(text, offset, byte_size(text) - offset)
        {row, remaining} = take_row(tail, @row_cells, [])
        next = byte_size(text) - byte_size(remaining)
        description = DraftAttachment.snapshot_label(kind)

        items =
          page_items(
            origin,
            identity,
            {offset, previous},
            next,
            byte_size(text),
            {literal(label), description},
            [IO.iodata_to_binary(Enum.reverse(row))]
          )

        {:ok, items, %{status: "#{description} · bytes #{offset}–#{next} of #{byte_size(text)}"}}

      {:error, {:remote_unavailable, _reason}} ->
        {:error, "The original Agent conversation disconnected."}

      _unavailable ->
        {:error, "The snapshot is no longer available in this draft."}
    end
  catch
    :exit, _reason -> {:error, "The original Agent conversation disconnected."}
  end

  def async_fetch(%Context{picker_ui: %{context: %{origin: origin, confirmation: identity}}}) do
    {:ok,
     [
       %Item{id: :list, label: "Keep snapshot"},
       %Item{id: {:remove, origin, identity}, label: "Remove snapshot from draft"}
     ], %{status: "Removing a snapshot does not change the source file."}}
  end

  @impl true
  @spec preview(Item.t(), Source.preview_context()) :: [[Source.preview_segment()]] | nil
  def preview(%Item{meta: %{rows: rows}}, context) do
    fg = Map.get(context.intent.frame.theme, :fg, 0xCCCCCC)
    Enum.map(rows, &[{&1, fg, false}])
  end

  def preview(_item, _context), do: nil

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(
        %Item{id: {:page, _, _}},
        %State{frontend: %{capabilities: %{frontend_type: :tui}, terminal_viewport: viewport}} =
          state
      )
      when viewport.cols < @min_terminal_cols or viewport.rows < @min_terminal_rows do
    NoticeWorkflow.publish(
      state,
      "Enlarge the terminal to at least 24×8 to inspect the snapshot."
    )
  end

  def on_select(%Item{id: {:page, origin, {identity, _, _} = page}}, state) do
    with true <- current_snapshot?(state, origin, identity),
         {:ok, fetch} <- attachment_fetch(state, origin, identity) do
      PickerUI.open(state, __MODULE__, %{origin: origin, page: page, fetch: fetch})
    else
      _unavailable -> stale(state)
    end
  end

  def on_select(%Item{id: {:confirm_remove, origin, identity}}, state) do
    if current_snapshot?(state, origin, identity) do
      PickerUI.open(state, __MODULE__, %{origin: origin, confirmation: identity})
    else
      stale(state)
    end
  end

  def on_select(%Item{id: {:remove, {:new_task, opening} = origin, identity}}, state) do
    if current_snapshot?(state, origin, identity),
      do: NewTask.remove(state, opening, identity),
      else: stale(state)
  end

  def on_select(%Item{id: {:remove, {owner, target} = origin, identity}}, state) do
    if current_snapshot?(state, origin, identity),
      do: DraftWorkflow.remove_attachment(state, owner, target, identity),
      else: stale(state)
  end

  def on_select(%Item{id: {:add_file, origin}}, state) do
    case current_origin(state) do
      {^origin, _attachments} -> MingaEditor.UI.Picker.FileAttachmentSource.open(state, origin)
      _changed -> stale(state)
    end
  end

  def on_select(%Item{id: {:add_buffer, {:new_task, opening}}}, state) do
    case NewTask.source_buffer(state, opening) do
      buffer when is_pid(buffer) ->
        case SelectionAttachment.capture_buffer(state) do
          {:ok, snapshot} -> NewTask.attach(state, opening, snapshot)
          {:error, reason} -> NoticeWorkflow.publish(state, "Cannot attach buffer: #{reason}")
        end

      _changed ->
        stale(state)
    end
  end

  def on_select(%Item{id: {:add_diagnostics, {:new_task, opening} = origin}}, state) do
    case NewTask.source_buffer(state, opening) do
      buffer when is_pid(buffer) ->
        MingaEditor.UI.Picker.DiagnosticAttachmentSource.open_buffer(state, buffer, origin)

      _changed ->
        stale(state)
    end
  end

  def on_select(%Item{id: {:image, object_id}}, state) do
    state |> InlineObjects.run(object_id, :open) |> PickerUI.close()
  end

  def on_select(%Item{id: :list}, state), do: open(state)
  def on_select(_item, state), do: state

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: {:page, _origin, {_identity, 0, []}}}) do
    [{"Inspect snapshot", :inspect}, {"Remove attachment", :remove}]
  end

  def actions(%Item{id: {:image, _object_id}}) do
    [{"Open image", :open_image}, {"Remove image", :remove_image}]
  end

  def actions(_item), do: []

  @impl true
  @spec on_action(term(), Item.t(), State.t()) :: State.t()
  def on_action(:inspect, item, state), do: on_select(item, state)

  def on_action(:remove, %Item{id: {:page, origin, {identity, _, _}}}, state) do
    on_select(%Item{id: {:confirm_remove, origin, identity}, label: ""}, state)
  end

  def on_action(:open_image, %Item{id: {:image, object_id}}, state),
    do: state |> InlineObjects.run(object_id, :open) |> PickerUI.close()

  def on_action(:remove_image, %Item{id: {:image, object_id}}, state) do
    updated = InlineObjects.run(state, object_id, :remove)

    if current_origin(updated) == nil and live_composer_images(updated) == [] do
      PickerUI.close(updated)
    else
      open(updated)
    end
  end

  def on_action(_action, _item, state), do: state

  @spec attachment_fetch(State.t(), origin(), identity()) ::
          {:ok, (-> term())} | :unavailable
  defp attachment_fetch(state, {:new_task, _} = origin, identity) do
    case current_origin(state) do
      {^origin, attachments} ->
        case List.keyfind(attachments, identity, 0) do
          {^identity, {kind, source, label, text}} ->
            {:ok, fn -> {:ok, {kind, source, label, nil, nil}, text} end}

          nil ->
            :unavailable
        end

      _changed ->
        :unavailable
    end
  end

  defp attachment_fetch(_state, {_owner, {session, record}}, identity)
       when node(session) == node() do
    # minga:allow-blocking — async_fetch/1 runs this closure in the picker fetch worker (async?/0 is true)
    {:ok, fn -> Session.read_draft_attachment(session, record, identity) end}
  end

  defp attachment_fetch(state, {_owner, {session, _record}}, identity) do
    case SessionClient.driver(state, session) do
      %SessionClient.Attachment{} = driver ->
        {:ok, fn -> SessionClient.drive(driver, {:composer, {:inspect_attachment, identity}}) end}

      _without_receipt ->
        :unavailable
    end
  end

  @spec current_origin(State.t()) :: {origin(), list()} | nil
  defp current_origin(state), do: NewTask.origin(state) || composer_origin(state)

  @spec composer_origin(State.t()) :: {origin(), [DraftSnapshot.attachment()]} | nil
  defp composer_origin(
         %State{
           last_conversation: id,
           workspace: %{
             agent_ui: %{
               draft_save: %DraftSave{target: {session, id} = target, attachments: attachments}
             }
           }
         } = state
       )
       when is_binary(id) do
    if Conversations.session(state) == session, do: {{id, target}, attachments}
  end

  defp composer_origin(_state), do: nil

  @spec current_snapshot?(State.t(), origin(), identity()) :: boolean()
  defp current_snapshot?(state, origin, identity) do
    case origin do
      {:new_task, _} ->
        case current_origin(state) do
          {^origin, offers} -> List.keymember?(offers, identity, 0)
          _changed -> false
        end

      _composer ->
        current_composer_snapshot?(state, origin, identity)
    end
  end

  @spec current_composer_snapshot?(State.t(), origin(), identity()) :: boolean()
  defp current_composer_snapshot?(state, origin, identity) do
    case current_origin(state) do
      {^origin, attachments} ->
        Enum.any?(attachments, &(DraftAttachment.identity(&1) == identity))

      _changed ->
        false
    end
  end

  @spec page_items(
          origin(),
          identity(),
          {non_neg_integer(), [non_neg_integer()]},
          non_neg_integer(),
          non_neg_integer(),
          {String.t(), String.t()},
          [String.t()]
        ) :: [Item.t()]
  defp page_items(origin, identity, {offset, previous}, next, total, {label, description}, rows) do
    meta = %{rows: rows}

    trailing = [
      %Item{id: {:confirm_remove, origin, identity}, label: "Remove snapshot…", meta: meta},
      %Item{id: :list, label: "Back to attachments", meta: meta}
    ]

    trailing =
      case previous do
        [prior | rest] ->
          [page_item(origin, {identity, prior, rest}, "Previous page", meta) | trailing]

        [] ->
          trailing
      end

    trailing =
      if next < total,
        do: [
          page_item(origin, {identity, next, [offset | previous]}, "Next page", meta) | trailing
        ],
        else: trailing

    [%Item{id: :display, label: label, description: description, meta: meta} | trailing]
  end

  @spec page_item(origin(), page(), String.t(), map()) :: Item.t()
  defp page_item(origin, page, label, meta),
    do: %Item{id: {:page, origin, page}, label: label, meta: meta}

  @spec take_row(binary(), non_neg_integer(), [iodata()]) :: {[iodata()], binary()}
  defp take_row("\n" <> rest, _left, row), do: {row, rest}
  defp take_row(rest, 0, row), do: {row, rest}
  defp take_row("", _left, row), do: {row, ""}

  defp take_row(text, left, row) do
    {grapheme, remaining} = String.next_grapheme(text)
    literal = literal(grapheme)
    # A frontend can render a narrow base character as a two-cell emoji.
    width = max(Unicode.display_width(literal), min(byte_size(grapheme), 2))

    if width > left,
      do: {row, text},
      else: take_row(remaining, left - width, [literal | row])
  end

  @spec literal(String.t()) :: String.t()
  defp literal(text), do: for(<<cp::utf8 <- text>>, into: "", do: literal_codepoint(cp))

  @spec literal_codepoint(non_neg_integer()) :: String.t()
  defp literal_codepoint(cp) when cp in 0..31 or cp in 127..159,
    do: "\\x" <> Base.encode16(<<cp>>)

  defp literal_codepoint(cp), do: <<cp::utf8>>

  @spec stale(State.t()) :: State.t()
  defp stale(state),
    do: NoticeWorkflow.publish(state, "The Agent draft changed. Reopen its attachments.")

  @spec live_composer_images(State.t()) :: [{DraftImages.object_id(), DraftImages.Image.t()}]
  defp live_composer_images(%State{workspace: %{agent_ui: %{panel: panel}}}) do
    case panel do
      %{prompt_buffer: buffer, draft_images: images} when is_pid(buffer) ->
        collect_live_images(panel, images)

      _none ->
        []
    end
  catch
    :exit, _reason -> []
  end

  defp live_composer_images(_state), do: []

  @spec collect_live_images(map(), DraftImages.t()) ::
          [{DraftImages.object_id(), DraftImages.Image.t()}]
  defp collect_live_images(panel, images) do
    if DraftImages.empty?(images) do
      []
    else
      text = PromptBuffer.prompt_text(panel)

      images
      |> DraftImages.live_ids(text)
      |> Enum.flat_map(&fetch_image_entry(images, &1))
      |> Enum.sort_by(fn {_id, image} -> image.number end)
    end
  end

  @spec fetch_image_entry(DraftImages.t(), DraftImages.object_id()) ::
          [{DraftImages.object_id(), DraftImages.Image.t()}]
  defp fetch_image_entry(images, object_id) do
    case DraftImages.fetch(images, object_id) do
      {:ok, image} -> [{object_id, image}]
      :error -> []
    end
  end

  @spec image_format_label(String.t()) :: String.t()
  defp image_format_label("image/png"), do: "PNG"
  defp image_format_label("image/jpeg"), do: "JPEG"
  defp image_format_label("image/jpg"), do: "JPEG"
  defp image_format_label("image/gif"), do: "GIF"
  defp image_format_label("image/webp"), do: "WebP"
  defp image_format_label(other), do: other |> String.split("/") |> List.last() |> String.upcase()

  @spec image_size_label(non_neg_integer()) :: String.t()
  defp image_size_label(bytes) when bytes < 1024, do: "#{bytes} B"
  defp image_size_label(bytes) when bytes < 1_048_576, do: "#{round(bytes / 1024)} KB"

  defp image_size_label(bytes),
    do: :erlang.float_to_binary(bytes / 1_048_576, decimals: 1) <> " MB"
end
