defmodule MingaEditor.Control.Screen do
  @moduledoc """
  The BEAM-owned read contract for what Minga's chrome shows right now, in plain JSON-ready maps.

  `read/2` builds the same semantic UI model the render pipeline hands every frontend (`MingaEditor.RenderModel.UI.Builder`), so the macOS app and the terminal show exactly what this returns, and a reader needs no screenshot or screen recording. It returns the status line, every open popup and its entries, notifications, and the agent conversation: its status, model, thinking level, composer text, completion list and queue. Message bodies (the composer's draft, transcript messages, notification bodies, queued-input previews and conversation excerpts from a Sessions replacement) are included only with `bodies: true`, so the same contract serves a reader that must not see them. Even then a composer draft that is a credential command (`/login`, `/auth` with a key, or one indented to dodge detection) is masked, because the user is typing a secret.

  Every list and string is bounded, so one read always fits in a frame. Reading never changes editor state.
  """

  alias Minga.RenderModel.UI
  alias Minga.RenderModel.UI.AgentChat
  alias Minga.RenderModel.UI.AgentChat.ApprovalView
  alias Minga.RenderModel.UI.AgentChat.MarkdownBlock
  alias Minga.RenderModel.UI.AgentChat.PromptCompletion
  alias Minga.RenderModel.UI.AgentChat.ToolCallView
  alias Minga.RenderModel.UI.StatusBar
  alias Minga.RenderModel.UI.StatusBar.Segment
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Control
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Layout
  alias MingaEditor.MinibufferData
  alias MingaEditor.RenderModel.UI.Builder, as: UIBuilder
  alias MingaEditor.RenderPipeline
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.Shell.Traditional.{ActMenuWorkflow, SessionsSidebarWorkflow}
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Picker
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.UI.Picker.Item

  @max_entries 25
  @max_label_bytes 256
  @max_text_bytes 2_048
  @max_composer_bytes 8_192
  @max_transcript 40

  @typedoc """
  Read options: `bodies` (default false) includes message bodies, and `transcript_limit` (0 to #{@max_transcript}, default 0) is how many of the newest transcript messages to include when bodies are on.
  """
  @type opt :: {:transcript_limit, non_neg_integer()} | {:bodies, boolean()}

  @doc "Returns the most transcript messages one read can include."
  @spec max_transcript() :: pos_integer()
  def max_transcript, do: @max_transcript

  @doc "Returns the most entries one popup lists."
  @spec max_entries() :: pos_integer()
  def max_entries, do: @max_entries

  @doc "Reads what the editor's chrome shows, from the semantic UI model every frontend renders."
  @spec read(EditorState.t(), [opt()]) :: map()
  def read(%EditorState{} = state, opts \\ []) do
    # Layout and the agent content stage give the composer the same projection a frame carries; the throwaway
    # input is dropped afterwards, so reading leaves the renderer's caches and leases alone.
    input = state |> Input.from_editor_state() |> RenderPipeline.compute_layout()
    {_frames, _cursor, input} = Content.build_agent_chat_content(input, Layout.get(input))
    ctx = Context.from_editor_state(input)

    ui =
      UIBuilder.build_ui(ctx, ctx.intent.frame.status_bar_data, MinibufferData.from_state(state))

    case Control.current_picker(state) do
      {:ok, %Picker{source: MingaEditor.UI.Picker.ReviewCheckSource}} ->
        project(%{ui | picker: nil}, nil, opts)

      _other ->
        project(ui, picker_entries(state, Keyword.get(opts, :bodies) == true), opts)
    end
  end

  @doc """
  Projects a semantic UI model into the read contract.

  `picker_entries` are the open picker's offered choices in activation order, as `read/2` takes them from the picker's activation offer, so an entry's `index` is what a later activation names.
  """
  @spec project(UI.t(), [map()] | nil, [opt()]) :: map()
  def project(%UI{} = ui, picker_entries, opts \\ []) do
    bodies? = Keyword.get(opts, :bodies, false) == true

    limit =
      if bodies?,
        do: opts |> Keyword.get(:transcript_limit, 0) |> min(@max_transcript) |> max(0),
        else: 0

    %{
      "focus" => focus(ui.focus_owner),
      "status_line" => status_line(ui.status_bar),
      "popups" => popups(ui, picker_entries),
      "notifications" => notifications(ui.notifications, bodies?),
      "agent" => agent(ui.agent_chat, ui.agent_queue, limit, bodies?)
    }
  end

  # ── Focus and status line ────────────────────────────────────────────────

  @spec focus(UI.FocusOwner.t() | nil) :: String.t() | nil
  defp focus(%UI.FocusOwner{surface: surface}), do: Atom.to_string(surface)
  defp focus(_owner), do: nil

  @spec status_line(StatusBar.t() | nil) :: map() | nil
  defp status_line(%StatusBar{data: %{modeline_segments: %{left: left, right: right}} = data}) do
    %{
      "left" => Enum.map(left, &segment/1),
      "right" => Enum.map(right, &segment/1),
      "message" => optional_text(Map.get(data, :message), @max_text_bytes)
    }
  end

  defp status_line(%StatusBar{data: data}) do
    %{
      "left" => [],
      "right" => [],
      "message" => optional_text(Map.get(data, :message), @max_text_bytes)
    }
  end

  defp status_line(_status_bar), do: nil

  @spec segment(Segment.t()) :: map()
  defp segment(%Segment{} = segment) do
    %{
      "id" => Atom.to_string(segment.id),
      "text" => bounded(segment.text, @max_label_bytes),
      "label" => bounded(segment.label, @max_label_bytes)
    }
  end

  # ── Popups ───────────────────────────────────────────────────────────────

  @spec popups(UI.t(), [map()] | nil) :: [map()]
  defp popups(ui, picker_entries) do
    [
      picker_popup(ui.picker, picker_entries),
      composer_completion_popup(ui.agent_chat),
      completion_popup(ui.completion),
      minibuffer_popup(ui.minibuffer),
      which_key_popup(ui.which_key)
    ]
    |> Enum.reject(&is_nil/1)
  end

  @spec picker_popup(UI.Picker.t() | nil, [map()] | nil) :: map() | nil
  defp picker_popup(%UI.Picker{visible?: true} = picker, entries) do
    entries = entries || []

    %{
      "kind" => "picker",
      "title" => bounded(picker.title, @max_label_bytes),
      "query" => bounded(picker.query, @max_label_bytes),
      "total" => length(entries),
      "entries" => Enum.take(entries, @max_entries),
      "truncated" => length(entries) > @max_entries
    }
  end

  defp picker_popup(_picker, entries) when is_list(entries) do
    %{
      "kind" => "sessions_sidebar",
      "title" => "Sessions",
      "query" => "",
      "total" => length(entries),
      "entries" => Enum.take(entries, @max_entries),
      "truncated" => length(entries) > @max_entries
    }
  end

  defp picker_popup(_picker, _entries), do: nil

  @spec composer_completion_popup(AgentChat.t() | nil) :: map() | nil
  defp composer_completion_popup(%AgentChat{
         visible?: true,
         prompt_completion: %PromptCompletion{candidates: [_ | _]} = completion
       }) do
    %{
      "kind" => "composer_completion",
      "type" => Atom.to_string(completion.type),
      "selected" => completion.selected,
      "note" => bounded(completion.note, @max_label_bytes),
      "entries" =>
        completion.candidates
        |> Enum.with_index()
        |> Enum.map(fn {candidate, index} ->
          %{
            "index" => index,
            "label" => bounded(candidate.name, @max_label_bytes),
            "detail" => bounded(candidate.detail, @max_label_bytes),
            "selected" => index == completion.selected
          }
        end)
    }
  end

  defp composer_completion_popup(_chat), do: nil

  @spec completion_popup(UI.Completion.t() | nil) :: map() | nil
  defp completion_popup(%UI.Completion{visible?: true} = completion) do
    %{
      "kind" => "completion",
      "selected" => completion.selected_offset,
      "total" => completion.matched_count,
      "entries" =>
        completion.items
        |> Enum.take(@max_entries)
        |> Enum.with_index()
        |> Enum.map(fn {item, index} ->
          %{
            "index" => index,
            "label" => bounded(item.label, @max_label_bytes),
            "detail" => bounded(item.detail, @max_label_bytes),
            "selected" => index == completion.selected_offset
          }
        end)
    }
  end

  defp completion_popup(_completion), do: nil

  @spec minibuffer_popup(UI.Minibuffer.t() | nil) :: map() | nil
  defp minibuffer_popup(%UI.Minibuffer{visible?: true} = minibuffer) do
    %{
      "kind" => "minibuffer",
      "mode" => Atom.to_string(minibuffer.mode),
      "prompt" => bounded(minibuffer.prompt, @max_label_bytes),
      "input" => bounded(minibuffer.input, @max_label_bytes),
      "selected" => minibuffer.selected_index,
      "total" => minibuffer.total_candidates,
      "entries" =>
        minibuffer.candidates
        |> Enum.take(@max_entries)
        |> Enum.with_index()
        |> Enum.map(fn {candidate, index} ->
          %{
            "index" => index,
            "label" => bounded(candidate.label, @max_label_bytes),
            "detail" => bounded(candidate.description, @max_label_bytes),
            "selected" => index == minibuffer.selected_index
          }
        end)
    }
  end

  defp minibuffer_popup(_minibuffer), do: nil

  @spec which_key_popup(UI.WhichKey.t() | nil) :: map() | nil
  defp which_key_popup(%UI.WhichKey{visible: true} = which_key) do
    %{
      "kind" => "which_key",
      "path" => bounded(which_key.path, @max_label_bytes),
      "entries" =>
        which_key.entries
        |> Enum.take(@max_entries * 2)
        |> Enum.map(fn entry ->
          %{
            "key" => bounded(entry.key, @max_label_bytes),
            "label" => bounded(entry.label, @max_label_bytes)
          }
        end)
    }
  end

  defp which_key_popup(_which_key), do: nil

  @doc """
  Returns the open picker's offered choices (or the focused Sessions sidebar's session rows) in activation order, or nil when neither is open.

  Each entry's `index` identifies the row to activate. For a Sessions replacement, send back the
  displayed `offer` with the index. Its index identifies a row in the provider's full snapshot and
  can skip headings or other rows editor control cannot select. Provider labels and details are
  included only when `bodies?` is true.
  """
  @spec picker_entries(EditorState.t(), boolean()) :: [map()] | nil
  def picker_entries(%EditorState{} = state, bodies? \\ false) do
    case Control.current_picker(state) do
      {:ok, %Picker{source: MingaEditor.UI.Picker.ReviewCheckSource}} ->
        nil

      {:ok, %Picker{activation_offer: %ActivationOffer{} = offer}} ->
        offer
        |> ActivationOffer.offered_items()
        |> Enum.with_index()
        |> Enum.reject(fn {{_activation_id, _index, item}, _position} ->
          Item.native_only?(item)
        end)
        |> Enum.map(fn {{_activation_id, _index, %Item{} = item}, position} ->
          %{
            "index" => position,
            "label" => bounded(item.label, @max_label_bytes),
            "detail" => bounded(item.description, @max_label_bytes),
            "active" => item.active == true
          }
        end)

      _other ->
        sessions_sidebar_entries(state, bodies?)
    end
  end

  @spec sessions_sidebar_entries(EditorState.t(), boolean()) :: [map()] | nil
  defp sessions_sidebar_entries(%EditorState{} = state, bodies?) do
    if SessionsSidebarWorkflow.control_focused?(state) and is_nil(ActMenuWorkflow.current(state)) do
      active_id = Conversations.focused_id(state) || state.last_conversation

      {offer, entries} = SessionsSidebarWorkflow.control_session_choices(state, bodies?)

      entries
      |> Enum.with_index()
      |> Enum.map(fn {entry, position} -> session_choice(entry, position, active_id, offer) end)
    end
  end

  @spec session_choice(map(), non_neg_integer(), String.t() | nil, pos_integer() | nil) :: map()
  defp session_choice(entry, position, active_id, offer) do
    choice = %{
      "index" => position,
      "label" => bounded(entry.title, @max_label_bytes),
      "detail" => bounded(entry.subtitle, @max_label_bytes),
      "active" => entry.session_id == active_id
    }

    if is_integer(offer),
      do: Map.merge(choice, %{"index" => entry.row_id - 1, "offer" => offer}),
      else: choice
  end

  # ── Notifications ────────────────────────────────────────────────────────

  @spec notifications(UI.Notifications.t() | nil, boolean()) :: [map()]
  defp notifications(%UI.Notifications{items: items}, bodies?) when is_list(items) do
    items
    |> Enum.take(@max_entries)
    |> Enum.map(fn item ->
      %{
        "level" => Atom.to_string(item.level),
        "title" => bounded(item.title, @max_label_bytes),
        "body" => if(bodies?, do: bounded(item.body, @max_text_bytes)),
        "source" => bounded(item.source, @max_label_bytes),
        "actions" => Enum.map(item.actions, &bounded(&1.label, @max_label_bytes))
      }
    end)
  end

  defp notifications(_notifications, _bodies?), do: []

  # ── Agent conversation ───────────────────────────────────────────────────

  @spec agent(AgentChat.t() | nil, UI.Queue.t() | nil, non_neg_integer(), boolean()) ::
          map() | nil
  defp agent(%AgentChat{visible?: true} = chat, queue, transcript_limit, bodies?) do
    prompt = chat.prompt || ""

    masked? =
      SlashCommand.sensitive_command?(prompt) or SlashCommand.indented_credential_command?(prompt)

    %{
      "title" => optional_text(chat.title, @max_label_bytes),
      "status" => Atom.to_string(chat.status),
      "lifecycle" => lifecycle(chat.lifecycle),
      "headline" => bounded(chat.lifecycle_headline, @max_label_bytes),
      "model" => bounded(chat.model_name || "", @max_label_bytes),
      "thinking" => bounded(chat.thinking_level || "", @max_label_bytes),
      "context_usage" => context_usage(chat.context_usage),
      "composer" => %{
        "text" => composer_text(prompt, bodies?, masked?),
        "masked" => bodies? and masked?,
        "empty" => prompt == "",
        "focused" => chat.input_focused,
        "line_count" => chat.prompt_line_count || 1,
        "attachments" => chat.draft_attachment_count
      },
      "pending_question" => chat.pending_question != nil,
      "pending_model_change" => optional_text(chat.pending_model_change, @max_label_bytes),
      "queue" => queue_map(queue, bodies?),
      "transcript" => transcript(chat.resident_messages, transcript_limit),
      "transcript_truncated" =>
        chat.resident_truncated? or length(chat.resident_messages) > transcript_limit
    }
  end

  defp agent(_chat, _queue, _limit, _bodies?), do: nil

  @spec composer_text(String.t(), boolean(), boolean()) :: String.t() | nil
  defp composer_text(_prompt, false, _masked?), do: nil
  defp composer_text(_prompt, true, true), do: nil
  defp composer_text(prompt, true, false), do: bounded(prompt, @max_composer_bytes)

  @spec lifecycle(AgentChat.lifecycle()) :: String.t()
  defp lifecycle({:failed, _sentence, _remedy}), do: "failed"
  defp lifecycle(lifecycle) when is_atom(lifecycle), do: Atom.to_string(lifecycle)

  @spec context_usage(AgentChat.context_usage() | nil) :: String.t() | nil
  defp context_usage({label, _detail}), do: bounded(label, @max_label_bytes)
  defp context_usage(_usage), do: nil

  @spec queue_map(UI.Queue.t() | nil, boolean()) :: map() | nil
  defp queue_map(%UI.Queue{visible?: true} = queue, bodies?) do
    %{
      "focused" => queue.focused?,
      "summary" => bounded(queue.summary, @max_label_bytes),
      "pending" =>
        Enum.map(Enum.take(queue.pending, @max_entries), &queue_row(&1, queue, bodies?)),
      "removed" =>
        Enum.map(Enum.take(queue.removed, @max_entries), &queue_row(&1, queue, bodies?))
    }
  end

  defp queue_map(_queue, _bodies?), do: nil

  @spec queue_row(UI.Queue.row(), UI.Queue.t(), boolean()) :: map()
  defp queue_row(row, queue, bodies?) do
    %{
      "kind" => Atom.to_string(row.kind),
      "label" => bounded(row.label, @max_label_bytes),
      "preview" => if(bodies?, do: bounded(row.preview, @max_text_bytes)),
      "selected" => row.id == queue.selected_id
    }
  end

  @spec transcript([AgentChat.message()], non_neg_integer()) :: [map()]
  defp transcript(_messages, 0), do: []

  defp transcript(messages, limit) do
    messages
    |> Enum.map(&message/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.take(-limit)
  end

  @spec message(AgentChat.message()) :: map() | nil
  defp message({id, body}) when is_integer(id) and is_tuple(body), do: message(body)
  defp message({id, body, _presentation}) when is_integer(id), do: message(body)
  defp message({:user, text}), do: text_message("user", text)
  defp message({:user, text, _attachments}), do: text_message("user", text)
  defp message({:user, text, _attachments, :sent_now}), do: text_message("user", text)
  defp message({:assistant, text}), do: text_message("assistant", text)

  defp message({:styled_assistant, lines}),
    do: text_message("assistant", styled_text(lines))

  defp message({:assistant_markdown, blocks}) do
    text = Enum.map_join(blocks, "\n", &markdown_block_text/1)
    text_message("assistant", text)
  end

  defp message({:thinking, text, _streaming?, _duration_ms}), do: text_message("thinking", text)
  defp message({:tool_call, %ToolCallView{} = view}), do: tool_message(view)
  defp message({:styled_tool_call, %ToolCallView{} = view, _lines}), do: tool_message(view)

  defp message({:approval_tool_call, %ApprovalView{} = view}) do
    %{
      "role" => "approval",
      "text" => bounded(view.summary, @max_text_bytes),
      "actions" => Enum.map(view.actions, &bounded(&1.label, @max_label_bytes))
    }
  end

  defp message({:system, text, level}),
    do: text_message("system", text) |> Map.put("level", Atom.to_string(level))

  defp message(_other), do: nil

  @spec tool_message(ToolCallView.t()) :: map()
  defp tool_message(%ToolCallView{} = view) do
    %{
      "role" => "tool",
      "name" => bounded(view.name, @max_label_bytes),
      "text" => bounded(view.step, @max_text_bytes),
      "status" => Atom.to_string(view.status)
    }
  end

  @spec text_message(String.t(), String.t()) :: map()
  defp text_message(role, text), do: %{"role" => role, "text" => bounded(text, @max_text_bytes)}

  @spec markdown_block_text(MarkdownBlock.t()) :: String.t()
  defp markdown_block_text(%MarkdownBlock{kind: :table, header_cells: header, rows: rows}) do
    [header | rows]
    |> Enum.map_join("\n", fn row ->
      Enum.map_join(row, " | ", fn runs -> Enum.map_join(runs, "", &elem(&1, 0)) end)
    end)
  end

  defp markdown_block_text(%MarkdownBlock{lines: lines}), do: styled_text(lines)

  @spec styled_text([AgentChat.styled_line()]) :: String.t()
  defp styled_text(lines) do
    Enum.map_join(lines, "\n", fn runs -> Enum.map_join(runs, "", &elem(&1, 0)) end)
  end

  # ── Bounds ───────────────────────────────────────────────────────────────

  @spec optional_text(String.t() | nil, pos_integer()) :: String.t() | nil
  defp optional_text(text, max) when is_binary(text), do: bounded(text, max)
  defp optional_text(_text, _max), do: nil

  @spec bounded(String.t() | nil, pos_integer()) :: String.t()
  defp bounded(nil, _max), do: ""
  defp bounded(text, max) when is_binary(text) and byte_size(text) <= max, do: text

  defp bounded(text, max) when is_binary(text),
    do: Minga.Frontend.Protocol.Encoding.utf8_prefix_bytes(text, max)

  defp bounded(other, max), do: other |> to_string() |> bounded(max)
end
