defmodule MingaAgent.Session.Transcript do
  @moduledoc """
  Canonical ordered, identified agent transcript and frozen branch snapshots.

  Active order is indexed by `:array`; derived occurrence indexes target IDs and
  tool calls. A latest-change tree retains one ordinal record per current entry,
  never historical payloads. Append and targeted updates do not visit unchanged
  history. Explicit message/branch/snapshot list boundaries remain O(M).

  `since/2` atomically returns current entries, pins and source metadata. Equal
  cursors enumerate nothing. Changed discovery is O(log M + K), followed by
  O(K log K) ordering and indexed fetches, plus changed-payload processing.
  Structural replacement advances an exact reset generation. Runtime supplies
  the incarnation nonce; all transitions here are pure, including restore/reset.
  """

  alias MingaAgent.Branch
  alias MingaAgent.Message
  alias MingaAgent.TranscriptEntry
  alias MingaAgent.ToolCall
  alias MingaAgent.TurnUsage
  alias MingaAgent.Session.Transcript.Active
  alias MingaAgent.Session.Transcript.Changes
  alias MingaAgent.Session.Transcript.Cursor
  alias MingaAgent.Session.Transcript.Entry
  alias MingaAgent.Session.Transcript.Legacy
  alias MingaAgent.Session.Transcript.Snapshot
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Reference

  @typedoc "The streaming message kind that may replace the active tail."
  @type stream_kind :: :assistant | :thinking

  @typedoc "Decoded branch fields accepted by the canonical restore transition."
  @type restore_branch ::
          {name :: String.t(), messages :: [TranscriptEntry.payload()], message_ids :: [term()],
           created_at :: DateTime.t()}

  @typep pin_index :: :gb_trees.tree({non_neg_integer(), pos_integer()}, boolean())

  @max_u32 0xFFFFFFFF

  @typedoc "Canonical transcript state owned by one Session process."
  @type t :: %__MODULE__{
          active: Active.t(),
          incarnation: reference(),
          generation: non_neg_integer(),
          next_id: pos_integer(),
          branches: [Branch.t()],
          usage: TurnUsage.t(),
          pinned_ids: MapSet.t(pos_integer()),
          revision: non_neg_integer(),
          pin_revisions: %{optional(pos_integer()) => non_neg_integer()},
          pin_changes: pin_index(),
          usage_revision: non_neg_integer(),
          timestamp_revision: non_neg_integer(),
          last_changed_at: DateTime.t(),
          active_thinking: {pos_integer(), integer()} | nil,
          request_start: {non_neg_integer(), pos_integer()} | nil
        }

  @enforce_keys [
    :active,
    :incarnation,
    :generation,
    :next_id,
    :branches,
    :usage,
    :pinned_ids,
    :revision,
    :pin_revisions,
    :pin_changes,
    :usage_revision,
    :timestamp_revision,
    :last_changed_at,
    :active_thinking,
    :request_start
  ]
  defstruct @enforce_keys

  @type reset_reason :: Cursor.reset_reason()
  @type query_result ::
          {:snapshot, Snapshot.t()}
          | {:unchanged, Cursor.t()}
          | {:changes, Changes.t()}
          | {:reset, reset_reason(), Snapshot.t()}
          | {:error, :invalid_cursor}

  @doc "Creates a transcript using an incarnation minted by the Session runtime."
  @spec new([Message.t()], DateTime.t(), reference()) :: t()
  def new(messages, %DateTime{} = changed_at, incarnation)
      when is_list(messages) and is_reference(incarnation) do
    entries = identified(messages)

    %__MODULE__{
      active: Active.new(entries, 0),
      incarnation: incarnation,
      generation: 0,
      next_id: Enum.count(entries) + 1,
      branches: [],
      usage: TurnUsage.new(),
      pinned_ids: MapSet.new(),
      revision: 0,
      pin_revisions: %{},
      pin_changes: :gb_trees.empty(),
      usage_revision: 0,
      timestamp_revision: 0,
      last_changed_at: changed_at,
      active_thinking: nil,
      request_start: nil
    }
  end

  @doc """
  Restores a snapshot, invalidating all prior cursors on this incarnation.

  Snapshots with no IDs use one-based positions. Valid supplied IDs are kept.
  """
  @spec restore(
          t(),
          [TranscriptEntry.payload()],
          term(),
          [Branch.t() | restore_branch()],
          TurnUsage.t(),
          MapSet.t(pos_integer()),
          DateTime.t(),
          TranscriptEntry.facts_by_id()
        ) :: t()
  def restore(
        %__MODULE__{} = transcript,
        messages,
        message_ids,
        branches,
        %TurnUsage{} = usage,
        %MapSet{} = pinned_ids,
        %DateTime{} = changed_at,
        facts \\ %{}
      )
      when is_list(messages) and is_list(branches) do
    message_ids = snapshot_ids(messages, message_ids)
    first_id = max(transcript.next_id, highest_candidate_id(message_ids, branches) + 1)
    {entries, next_id} = normalize_messages(messages, message_ids, first_id, facts)
    {branches, next_id} = normalize_branches(branches, next_id)
    install_restored(transcript, entries, next_id, branches, usage, pinned_ids, changed_at)
  end

  @doc "Restores legacy display snapshots after resolving identities across their branch history."
  @spec restore_legacy(
          t(),
          [TranscriptEntry.payload()],
          term(),
          [restore_branch()],
          TurnUsage.t(),
          MapSet.t(pos_integer()),
          DateTime.t()
        ) :: t()
  def restore_legacy(%__MODULE__{} = transcript, messages, ids, branches, usage, pins, changed_at) do
    {entries, branches, pins, next_id} =
      Legacy.identify(messages, ids, branches, pins, transcript.next_id)

    install_restored(transcript, entries, next_id, branches, usage, pins, changed_at)
  end

  @spec install_restored(
          t(),
          [TranscriptEntry.t()],
          pos_integer(),
          [Branch.t()],
          TurnUsage.t(),
          MapSet.t(pos_integer()),
          DateTime.t()
        ) :: t()
  defp install_restored(transcript, entries, next_id, branches, usage, pinned_ids, changed_at) do
    next = reset_active(transcript, entries)

    %{
      next
      | next_id: next_id,
        branches: branches,
        usage: usage,
        pinned_ids: pinned_ids,
        last_changed_at: changed_at,
        usage_revision: next.revision,
        timestamp_revision: next.revision
    }
  end

  @doc "Returns an exact runtime-only source cursor without traversing entries."
  @spec cursor(t()) :: Cursor.t()
  def cursor(%__MODULE__{} = transcript) do
    Cursor.new(transcript.incarnation, transcript.generation, transcript.revision)
  end

  @type history_result ::
          {:ok, Cursor.t(), [Entry.t()], boolean()}
          | {:error, :invalid_range | :invalid_cursor | :anchor_unavailable}
          | {:reset, Cursor.reset_reason()}

  @doc """
  Reads an ordered page before an identified entry in the same transcript generation.

  Appends may advance the requested revision. The returned cursor identifies the
  actual read. A reset or missing anchor never falls back to another conversation.
  """
  @spec history_before(t(), Cursor.t(), pos_integer() | :tail, 1..64) :: history_result()
  def history_before(%__MODULE__{} = transcript, previous, anchor, limit)
      when (anchor == :tail or (is_integer(anchor) and anchor > 0)) and
             is_integer(limit) and limit in 1..64 do
    case Cursor.compare(
           previous,
           transcript.incarnation,
           transcript.generation,
           transcript.revision
         ) do
      {:unchanged, _cursor} -> read_history_before(transcript, anchor, limit)
      {:changes_since, _revision} -> read_history_before(transcript, anchor, limit)
      rejected -> rejected
    end
  end

  def history_before(%__MODULE__{}, _previous, _anchor, _limit), do: {:error, :invalid_range}

  @spec read_history_before(t(), pos_integer() | :tail, 1..64) ::
          {:ok, Cursor.t(), [Entry.t()], boolean()} | {:error, :anchor_unavailable}
  defp read_history_before(transcript, anchor, limit) do
    case Active.before(transcript.active, anchor, limit) do
      {:ok, entries, earlier?} -> {:ok, cursor(transcript), entries, earlier?}
      unavailable -> unavailable
    end
  end

  @doc """
  Returns one atomic snapshot, coalesced current changes, or unchanged outcome.

  Foreign, reset-generation and future cursors explicitly reset with a snapshot;
  malformed cursors are rejected without enumerating entries. This pure query
  does not catch runtime failures; Session preserves normal GenServer exits/timeouts.
  """
  @spec since(t(), :snapshot | Cursor.t() | term()) :: query_result()
  def since(%__MODULE__{} = transcript, :snapshot), do: {:snapshot, snapshot(transcript)}

  def since(%__MODULE__{} = transcript, previous) do
    case Cursor.compare(
           previous,
           transcript.incarnation,
           transcript.generation,
           transcript.revision
         ) do
      {:unchanged, _cursor} = unchanged -> unchanged
      {:changes_since, revision} -> {:changes, changes_since(transcript, revision)}
      {:reset, reason} -> {:reset, reason, snapshot(transcript)}
      {:error, :invalid_cursor} = error -> error
    end
  end

  defp changes_since(transcript, revision) do
    Changes.new(
      cursor(transcript),
      Active.changed_since(transcript.active, revision),
      pin_changes_since(transcript.pin_changes, revision),
      transcript.usage,
      transcript.last_changed_at,
      transcript.next_id,
      Active.size(transcript.active),
      %{
        usage_changed?: transcript.usage_revision > revision,
        timestamp_changed?: transcript.timestamp_revision > revision
      }
    )
  end

  @spec pin_changes_since(pin_index(), non_neg_integer()) :: [Changes.pin_fact()]
  defp pin_changes_since(index, revision) do
    {revision + 1, 0}
    |> :gb_trees.iterator_from(index)
    |> :gb_trees.next()
    |> collect_pin_changes([])
  end

  defp collect_pin_changes(:none, facts), do: facts

  defp collect_pin_changes({{_revision, id}, pinned?, iterator}, facts) do
    collect_pin_changes(:gb_trees.next(iterator), [{id, pinned?} | facts])
  end

  defp snapshot(transcript) do
    Snapshot.new(
      cursor(transcript),
      Active.snapshot(transcript.active),
      transcript.pinned_ids,
      transcript.usage,
      transcript.last_changed_at,
      transcript.next_id,
      Active.size(transcript.active)
    )
  end

  @doc "Returns active messages in transcript order."
  @spec messages(t()) :: [Message.t()]
  def messages(%__MODULE__{} = transcript),
    do: Active.messages(transcript.active)

  @doc "Returns the presentation facts along with the saved display messages and stable IDs."
  @spec persistence_rows(t()) ::
          {[Message.t()], [pos_integer()], TranscriptEntry.facts_by_id()}
  def persistence_rows(%__MODULE__{} = transcript),
    do: Active.persistence_rows(transcript.active)

  @doc "Returns the stable identity of the current tail."
  @spec last_entry_id(t()) :: pos_integer() | nil
  def last_entry_id(%__MODULE__{} = transcript) do
    case Active.at(transcript.active, -1) do
      nil -> nil
      entry -> entry.id
    end
  end

  @doc "Returns the active tail message, or nil for an empty transcript."
  @spec last_message(t()) :: Message.t() | nil
  def last_message(%__MODULE__{} = transcript) do
    case Active.at(transcript.active, -1) do
      nil -> nil
      entry -> entry.message
    end
  end

  @doc "Returns active stable-ID/message pairs in transcript order."
  @spec messages_with_ids(t()) :: [{pos_integer(), Message.t()}]
  def messages_with_ids(%__MODULE__{} = transcript) do
    Active.messages_with_ids(transcript.active)
  end

  @doc "Returns the immutable branch snapshots."
  @spec branches(t()) :: [Branch.t()]
  def branches(%__MODULE__{} = transcript), do: transcript.branches

  @doc "Returns cumulative transcript usage."
  @spec usage(t()) :: TurnUsage.t()
  def usage(%__MODULE__{} = transcript), do: transcript.usage

  @doc "Returns pinned active entry IDs."
  @spec pinned_ids(t()) :: MapSet.t(pos_integer())
  def pinned_ids(%__MODULE__{} = transcript), do: transcript.pinned_ids

  @doc "Records where live rows start for a new turn or an explicit Continue."
  @spec begin_request(t()) :: t()
  def begin_request(%__MODULE__{} = transcript) do
    %{transcript | request_start: {Active.size(transcript.active), transcript.next_id}}
  end

  @doc "Returns the first source ordinal that can belong to the live turn."
  @spec request_start(t()) :: non_neg_integer() | nil
  def request_start(%__MODULE__{request_start: {ordinal, _first_new_id}}), do: ordinal
  def request_start(%__MODULE__{request_start: nil}), do: nil

  @doc "Returns the visible answer from the live request's last model round, excluding thinking and status rows."
  @spec partial_answer(t()) :: String.t()
  def partial_answer(%__MODULE__{active: active} = transcript) do
    active
    |> partial_answer(Active.size(active) - 1, request_start(transcript) || 0, [])
    |> :erlang.iolist_to_binary()
  end

  defp partial_answer(active, ordinal, start, parts) when ordinal >= start do
    case Active.at(active, ordinal) do
      %Entry{message: {:assistant, text}} ->
        partial_answer(active, ordinal - 1, start, [text | parts])

      %Entry{message: {:thinking, _, _, _}} ->
        partial_answer(active, ordinal - 1, start, parts)

      %Entry{message: {:usage, _}} ->
        partial_answer(active, ordinal - 1, start, parts)

      %Entry{message: {:system, _, _}} ->
        partial_answer(active, ordinal - 1, start, parts)

      _boundary ->
        parts
    end
  end

  defp partial_answer(_active, _ordinal, _start, parts), do: parts
  @doc "Returns the live request’s visible assistant text, including text before tool rows."
  @spec interrupted_reply(t()) :: String.t()
  def interrupted_reply(%__MODULE__{request_start: nil}), do: ""

  def interrupted_reply(%__MODULE__{active: active, request_start: {start, _first_id}}) do
    active
    |> interrupted_parts(Active.size(active) - 1, start, [])
    |> Enum.join("\n\n")
  end

  @spec interrupted_parts(Active.t(), integer(), non_neg_integer(), [String.t()]) ::
          [String.t()]
  defp interrupted_parts(active, ordinal, start, parts) when ordinal >= start do
    case Active.at(active, ordinal) do
      %Entry{message: {:assistant, text}} ->
        interrupted_parts(active, ordinal - 1, start, [text | parts])

      _other_row ->
        interrupted_parts(active, ordinal - 1, start, parts)
    end
  end

  defp interrupted_parts(_active, _ordinal, _start, parts), do: parts

  @doc "Returns the transcript mutation revision."
  @spec revision(t()) :: non_neg_integer()
  def revision(%__MODULE__{} = transcript), do: transcript.revision

  @doc "Returns the last externally published transcript timestamp."
  @spec last_changed_at(t()) :: DateTime.t()
  def last_changed_at(%__MODULE__{} = transcript), do: transcript.last_changed_at

  @doc "Appends one newly identified message without traversing retained entries."
  @spec append(t(), TranscriptEntry.payload(), integer() | nil) :: t()
  def append(%__MODULE__{} = transcript, message, now_ms \\ nil),
    do: append_many(transcript, [message], now_ms)

  @doc "Appends a batch at one revision, allocating one stable ID per message."
  @spec append_many(t(), [TranscriptEntry.payload()], integer() | nil) :: t()
  def append_many(transcript, messages, now_ms \\ nil)
  def append_many(%__MODULE__{} = transcript, [], _now_ms), do: transcript

  def append_many(%__MODULE__{} = transcript, [first | _] = messages, now_ms)
      when is_integer(now_ms) or is_nil(now_ms) do
    transcript = fold_live_thinking(transcript, TranscriptEntry.message(first), now_ms)
    revision = transcript.revision + 1

    {active, next_id, pin_changes, pin_revisions, last_id, last_message} =
      Enum.reduce(
        messages,
        {transcript.active, transcript.next_id, transcript.pin_changes, transcript.pin_revisions,
         nil, nil},
        fn payload, {active, id, pin_changes, pin_revisions, _last_id, _last} ->
          entry = TranscriptEntry.new(id, payload)
          active = Active.append(active, entry, revision)
          message = entry.message

          if MapSet.member?(transcript.pinned_ids, id) do
            pin_changes = :gb_trees.insert({revision, id}, true, pin_changes)
            {active, id + 1, pin_changes, Map.put(pin_revisions, id, revision), id, message}
          else
            {active, id + 1, pin_changes, pin_revisions, id, message}
          end
        end
      )

    active_thinking =
      case last_message do
        {:thinking, _text, false, nil} ->
          transcript.active_thinking || if(is_integer(now_ms), do: {last_id, now_ms}, else: nil)

        _other ->
          nil
      end

    %{
      transcript
      | active: active,
        next_id: next_id,
        revision: revision,
        pin_changes: pin_changes,
        pin_revisions: pin_revisions,
        active_thinking: active_thinking
    }
  end

  # Live thinking folds to its one row as soon as Minga moves on to anything else (its answer, a tool call), so what
  # follows reads from its first word. More thinking keeps it open.
  defp fold_live_thinking(transcript, {:thinking, _text, _collapsed, _duration_ms}, _now_ms),
    do: transcript

  defp fold_live_thinking(transcript, _next, now_ms) do
    transcript = finalize_active_thinking(transcript, now_ms)

    case last_message(transcript) do
      {:thinking, text, false, recorded} ->
        update_at(transcript, -1, fn _ -> {:thinking, text, true, recorded} end)

      _tail ->
        transcript
    end
  end

  @doc "Replaces or appends the indexed streaming tail from a whole batch of chunks."
  @spec append_stream_tail(t(), stream_kind(), iodata(), integer() | nil, (-> DateTime.t() | nil)) ::
          t()
  def append_stream_tail(
        %__MODULE__{} = transcript,
        kind,
        chunks,
        now_ms \\ nil,
        occurred_at \\ fn -> nil end
      )
      when kind in [:assistant, :thinking] and (is_integer(now_ms) or is_nil(now_ms)) do
    stream_tail(
      transcript,
      kind,
      :erlang.iolist_to_binary(chunks),
      Active.at(transcript.active, -1),
      now_ms,
      occurred_at
    )
  end

  defp stream_tail(
         transcript,
         :assistant,
         fragment,
         %Entry{message: {:assistant, text}},
         _now_ms,
         _occurred_at
       ) do
    update_at(transcript, -1, fn _ -> Message.assistant(text <> fragment) end)
  end

  defp stream_tail(
         transcript,
         :thinking,
         fragment,
         %Entry{id: id, message: {:thinking, text, collapsed, nil}},
         now_ms,
         _occurred_at
       ) do
    transcript
    |> update_at(-1, fn _ -> Message.thinking(text <> fragment, collapsed) end)
    |> ensure_active_thinking(id, now_ms)
  end

  defp stream_tail(transcript, kind, fragment, _tail, now_ms, occurred_at) do
    payload = TranscriptEntry.occurring(stream_message(kind, fragment), occurred_at.())
    append(transcript, payload, now_ms)
  end

  @spec ensure_active_thinking(t(), pos_integer(), integer() | nil) :: t()
  defp ensure_active_thinking(
         %__MODULE__{active_thinking: nil} = transcript,
         entry_id,
         now_ms
       )
       when is_integer(now_ms),
       do: %{transcript | active_thinking: {entry_id, now_ms}}

  defp ensure_active_thinking(%__MODULE__{} = transcript, _entry_id, _now_ms), do: transcript

  @spec finalize_active_thinking(t(), integer() | nil) :: t()
  defp finalize_active_thinking(%__MODULE__{active_thinking: nil} = transcript, _now_ms),
    do: transcript

  defp finalize_active_thinking(
         %__MODULE__{active_thinking: {entry_id, started_at}} = transcript,
         now_ms
       ) do
    duration = compute_duration(started_at, now_ms)

    updated =
      transcript.active
      |> Active.id_ordinals(entry_id)
      |> Enum.reduce(transcript, fn ordinal, acc ->
        update_at(acc, ordinal, fn
          {:thinking, text, _collapsed, nil} -> {:thinking, text, true, duration}
          {:thinking, text, _collapsed, recorded} -> {:thinking, text, true, recorded}
          other -> other
        end)
      end)

    %{updated | active_thinking: nil}
  end

  @spec compute_duration(integer() | nil, integer() | nil) :: pos_integer() | nil
  defp compute_duration(nil, _now_ms), do: nil
  defp compute_duration(_started_at, nil), do: nil
  defp compute_duration(started_at, now_ms), do: min(max(now_ms - started_at, 1), @max_u32)

  @doc "Transforms every message while preserving entry identity and order."
  @spec transform_messages(t(), (Message.t() -> Message.t())) :: t()
  def transform_messages(%__MODULE__{} = transcript, transform) when is_function(transform, 1) do
    active = Active.transform(transcript.active, transform, transcript.revision + 1)
    install_active(transcript, active)
  end

  @doc "Transforms one indexed message while preserving its stable identity."
  @spec update_at(t(), integer(), (Message.t() -> Message.t())) :: t()
  def update_at(%__MODULE__{} = transcript, index, transform)
      when is_integer(index) and is_function(transform, 1) do
    active = Active.update_at(transcript.active, index, transform, transcript.revision + 1)
    install_active(transcript, active)
  end

  @doc "Toggles the first collapsible occurrence of a stable transcript ID."
  @spec toggle_message_collapse(t(), non_neg_integer()) :: t()
  def toggle_message_collapse(%__MODULE__{} = transcript, message_id)
      when is_integer(message_id) and message_id > 0 do
    index =
      transcript.active
      |> Active.id_ordinals(message_id)
      |> Enum.find(fn ordinal -> collapsible?(Active.at(transcript.active, ordinal).message) end)

    toggle_collapse_at(transcript, index)
  end

  def toggle_message_collapse(%__MODULE__{} = transcript, _message_id), do: transcript

  defp collapsible?({:tool_call, %ToolCall{}}), do: true
  defp collapsible?({:thinking, _, _, _}), do: true
  defp collapsible?(_message), do: false

  defp toggle_collapse_at(transcript, nil), do: transcript

  defp toggle_collapse_at(transcript, index) do
    update_at(transcript, index, fn
      {:tool_call, %ToolCall{} = tool_call} ->
        {:tool_call, ToolCall.toggle_collapsed(tool_call)}

      {:thinking, text, collapsed, duration_ms} ->
        {:thinking, text, !collapsed, duration_ms}
    end)
  end

  @doc "Checks that one exact current tool message still owns the displayed retained output."
  @spec retained_output(t(), pos_integer(), Reference.t()) ::
          {:ok, Reference.t()} | {:error, :output_unavailable | :output_changed}
  def retained_output(%__MODULE__{} = transcript, id, %Reference{} = expected)
      when is_integer(id) and id > 0 do
    case Active.id_ordinals(transcript.active, id) do
      [ordinal] -> retained_output_at(Active.at(transcript.active, ordinal), expected)
      _missing_or_ambiguous -> {:error, :output_unavailable}
    end
  end

  @spec retained_output_at(Entry.t() | nil, Reference.t()) ::
          {:ok, Reference.t()} | {:error, :output_unavailable | :output_changed}
  defp retained_output_at(
         %Entry{
           message: {:tool_call, %ToolCall{output: %Output{reference: %Reference{} = reference}}}
         },
         expected
       ) do
    if reference == expected, do: {:ok, reference}, else: {:error, :output_changed}
  end

  defp retained_output_at(_entry, _expected), do: {:error, :output_unavailable}

  @doc "Fetches the current/latest tool occurrence without traversing retained history."
  @spec current_tool_call(t(), String.t()) :: ToolCall.t() | nil
  def current_tool_call(%__MODULE__{} = transcript, id) when is_binary(id) do
    case Active.latest_tool_ordinal(transcript.active, id) do
      nil ->
        nil

      ordinal ->
        {:tool_call, tool} = Active.at(transcript.active, ordinal).message
        tool
    end
  end

  @doc "Updates only the current/latest indexed occurrence of a tool-call ID."
  @spec update_tool_call(t(), String.t(), (ToolCall.t() -> ToolCall.t())) :: t()
  def update_tool_call(%__MODULE__{} = transcript, tool_call_id, update)
      when is_binary(tool_call_id) and is_function(update, 1) do
    case Active.latest_tool_ordinal(transcript.active, tool_call_id) do
      nil ->
        transcript

      ordinal ->
        update_at(transcript, ordinal, fn {:tool_call, tool} ->
          {:tool_call, update.(tool)}
        end)
    end
  end

  @doc "Updates the exact tool-call row matching an invocation key, returning `:not_found` when absent."
  @spec update_tool_call_by_key(
          t(),
          MingaAgent.Tool.Invocation.key() | nil,
          (ToolCall.t() -> ToolCall.t())
        ) :: {:ok, t()} | :not_found
  def update_tool_call_by_key(%__MODULE__{}, nil, update) when is_function(update, 1),
    do: :not_found

  def update_tool_call_by_key(%__MODULE__{} = transcript, {_, _, _} = key, update)
      when is_function(update, 1) do
    case Active.tool_ordinals(transcript.active, key) do
      [ordinal] ->
        {:ok,
         update_at(transcript, ordinal, fn {:tool_call, tool} ->
           {:tool_call, update.(tool)}
         end)}

      _other ->
        :not_found
    end
  end

  @typep checkpoint_match :: {pos_integer(), (-> ToolCall.t())}
  @typep checkpoint_fallback :: {:update | :insert, checkpoint_match()} | nil

  @doc "Revises the exact checkpoint invocation, or an unkeyed row that matches the supplied checkpoint. Never adds a row."
  @spec update_checkpoint_tool_call(
          t(),
          MingaAgent.Tool.Invocation.key(),
          (ToolCall.t() -> ToolCall.t()),
          checkpoint_match() | nil
        ) :: t()
  def update_checkpoint_tool_call(
        %__MODULE__{} = transcript,
        {_, _, _id} = key,
        update,
        accepted \\ nil
      )
      when is_function(update, 1) do
    fallback = if accepted, do: {:update, accepted}
    apply_checkpoint_tool_update(transcript, key, update, fallback)
  end

  @doc """
  Revises the unique invocation from a checkpoint, or appends it if no matching row exists.
  An unkeyed row must follow the checkpoint's display floor and match its call's name and arguments.
  """
  @spec upsert_checkpoint_tool_call(
          t(),
          MingaAgent.Tool.Invocation.key(),
          pos_integer(),
          (ToolCall.t() -> ToolCall.t()),
          (-> ToolCall.t())
        ) :: t()
  def upsert_checkpoint_tool_call(
        %__MODULE__{} = transcript,
        {_, _, _id} = key,
        floor,
        update,
        init
      )
      when is_integer(floor) and floor > 0 and is_function(update, 1) and is_function(init, 0) do
    apply_checkpoint_tool_update(transcript, key, update, {:insert, {floor, init}})
  end

  @spec apply_checkpoint_tool_update(
          t(),
          MingaAgent.Tool.Invocation.key(),
          (ToolCall.t() -> ToolCall.t()),
          checkpoint_fallback()
        ) :: t()
  defp apply_checkpoint_tool_update(transcript, {_, _, id} = key, update, fallback) do
    case Active.tool_ordinals(transcript.active, key) do
      [ordinal] ->
        update_at(transcript, ordinal, fn {:tool_call, tool} -> {:tool_call, update.(tool)} end)

      [] ->
        fallback_checkpoint_tool_update(transcript, id, update, fallback)

      _ambiguous ->
        transcript
    end
  end

  @spec fallback_checkpoint_tool_update(
          t(),
          String.t(),
          (ToolCall.t() -> ToolCall.t()),
          checkpoint_fallback()
        ) :: t()
  defp fallback_checkpoint_tool_update(transcript, _id, _update, nil), do: transcript

  defp fallback_checkpoint_tool_update(transcript, id, update, fallback) do
    case Active.latest_tool_ordinal(transcript.active, id) do
      nil -> append_checkpoint_tool(transcript, update, fallback)
      ordinal -> update_unkeyed_checkpoint_tool(transcript, ordinal, update, fallback)
    end
  end

  @spec update_unkeyed_checkpoint_tool(
          t(),
          non_neg_integer(),
          (ToolCall.t() -> ToolCall.t()),
          checkpoint_fallback()
        ) :: t()
  defp update_unkeyed_checkpoint_tool(transcript, ordinal, update, fallback) do
    case {Active.at(transcript.active, ordinal), fallback} do
      {%{id: id, message: {:tool_call, %ToolCall{invocation_key: nil} = legacy}},
       {action, {floor, init}}}
      when id >= floor ->
        reconcile_unkeyed_tool(transcript, ordinal, legacy, init.(), update, action)

      _unrelated ->
        append_checkpoint_tool(transcript, update, fallback)
    end
  end

  @spec reconcile_unkeyed_tool(
          t(),
          non_neg_integer(),
          ToolCall.t(),
          ToolCall.t(),
          (ToolCall.t() -> ToolCall.t()),
          :update | :insert
        ) :: t()
  defp reconcile_unkeyed_tool(
         transcript,
         ordinal,
         %ToolCall{name: name, args: args} = legacy,
         %ToolCall{name: name, args: args},
         update,
         _action
       ) do
    update_at(transcript, ordinal, fn _message -> {:tool_call, update.(legacy)} end)
  end

  defp reconcile_unkeyed_tool(transcript, _ordinal, _legacy, call, update, :insert),
    do: append(transcript, {:tool_call, update.(call)})

  defp reconcile_unkeyed_tool(transcript, _ordinal, _legacy, _call, _update, :update),
    do: transcript

  @spec append_checkpoint_tool(t(), (ToolCall.t() -> ToolCall.t()), checkpoint_fallback()) :: t()
  defp append_checkpoint_tool(transcript, update, {:insert, {_floor, init}}),
    do: append(transcript, {:tool_call, update.(init.())})

  defp append_checkpoint_tool(transcript, _update, _only_update), do: transcript

  @doc "Collapses every expanded thinking entry without changing identity."
  @spec collapse_thinking(t(), integer() | nil) :: t()
  def collapse_thinking(%__MODULE__{} = transcript, now_ms \\ nil)
      when is_integer(now_ms) or is_nil(now_ms) do
    transcript
    |> finalize_active_thinking(now_ms)
    |> transform_messages(fn
      {:thinking, text, false, recorded} -> {:thinking, text, true, recorded}
      other -> other
    end)
  end

  @doc "Publishes a completed reply's summary as a presentation-only delta for its stable entry."
  @spec summarize_reply(t(), pos_integer(), TranscriptEntry.reply_summary()) :: t()
  def summarize_reply(%__MODULE__{} = transcript, id, summary) do
    install_active(
      transcript,
      Active.summarize_reply(transcript.active, id, summary, transcript.revision + 1)
    )
  end

  @doc "Adds one turn's usage to the transcript aggregate."
  @spec add_usage(t(), TurnUsage.t()) :: t()
  def add_usage(%__MODULE__{} = transcript, %TurnUsage{} = usage) do
    replace_usage(transcript, TurnUsage.add(transcript.usage, usage))
  end

  defp replace_usage(%{usage: usage} = transcript, usage), do: transcript

  defp replace_usage(transcript, usage) do
    revision = transcript.revision + 1
    %{transcript | usage: usage, revision: revision, usage_revision: revision}
  end

  @doc "Toggles a pin relationship for one stable transcript ID."
  @spec toggle_pin(t(), pos_integer()) :: t()
  def toggle_pin(%__MODULE__{} = transcript, message_id)
      when is_integer(message_id) and message_id > 0 do
    revision = transcript.revision + 1
    pinned? = not MapSet.member?(transcript.pinned_ids, message_id)

    pinned_ids =
      if pinned?,
        do: MapSet.put(transcript.pinned_ids, message_id),
        else: MapSet.delete(transcript.pinned_ids, message_id)

    next = %{transcript | pinned_ids: pinned_ids, revision: revision}

    if Active.has_id?(transcript.active, message_id) do
      pin_changes =
        case Map.fetch(transcript.pin_revisions, message_id) do
          {:ok, previous} -> :gb_trees.delete({previous, message_id}, transcript.pin_changes)
          :error -> transcript.pin_changes
        end

      %{
        next
        | pin_changes: :gb_trees.insert({revision, message_id}, pinned?, pin_changes),
          pin_revisions: Map.put(transcript.pin_revisions, message_id, revision)
      }
    else
      next
    end
  end

  @doc "Creates a frozen branch snapshot and truncates the active transcript."
  @spec branch_at(t(), integer(), DateTime.t()) ::
          {:ok, t(), Branch.t()} | {:error, String.t()}
  def branch_at(%__MODULE__{} = transcript, turn_index, %DateTime{} = created_at)
      when is_integer(turn_index) and turn_index >= 0 do
    count = Active.size(transcript.active)

    if turn_index >= count do
      {:error, "Turn index #{turn_index} is beyond the conversation length (#{count})"}
    else
      frozen = Active.freeze(transcript.active)
      branch = Branch.new("branch-#{Enum.count(transcript.branches) + 1}", frozen, created_at)
      entries = Enum.take(frozen, turn_index + 1)

      # Branches are immutable user-created checkpoints in creation order.
      # credo:disable-for-next-line Credo.Check.Refactor.AppendSingleItem
      branches = transcript.branches ++ [branch]
      next = reset_active(transcript, entries)
      {:ok, %{next | branches: branches}, branch}
    end
  end

  def branch_at(%__MODULE__{}, turn_index, %DateTime{})
      when is_integer(turn_index) do
    {:error, "Turn index #{turn_index} is invalid."}
  end

  @doc "Switches to a one-based branch snapshot without renumbering its entries."
  @spec switch_branch(t(), integer()) :: {:ok, t()} | {:error, String.t()}
  def switch_branch(%__MODULE__{} = transcript, branch_index)
      when is_integer(branch_index) and branch_index >= 0 do
    case Enum.at(transcript.branches, branch_index - 1) do
      nil ->
        {:error, "Branch #{branch_index} not found. Use /branches to list."}

      %Branch{} = branch ->
        pins = retain_branch_pins(transcript.pinned_ids, transcript.branches)
        next = reset_active(transcript, branch.entries)

        {:ok, %{next | pinned_ids: pins}}
    end
  end

  def switch_branch(%__MODULE__{}, branch_index) when is_integer(branch_index) do
    {:error, "Branch #{branch_index} not found. Use /branches to list."}
  end

  @doc "Compacts the active transcript to retained stable IDs and preserves branches."
  @spec compact(t(), [pos_integer()]) :: t()
  def compact(%__MODULE__{} = transcript, retained_ids) when is_list(retained_ids) do
    retained = MapSet.new(retained_ids)
    entries = Enum.filter(Active.freeze(transcript.active), &MapSet.member?(retained, &1.id))

    if Enum.count(entries) == Active.size(transcript.active) do
      transcript
    else
      next = reset_active(transcript, entries)

      case transcript.request_start do
        nil ->
          next

        # IDs minted before admission are all lower than the next ID at admission.
        {_ordinal, first_new_id} ->
          start = Enum.count(entries, &(&1.id < first_new_id))
          %{next | request_start: {start, first_new_id}}
      end
    end
  end

  @doc "Resets the active transcript and usage for a new logical session."
  @spec reset(t(), [Message.t()]) :: t()
  def reset(%__MODULE__{} = transcript, messages) when is_list(messages) do
    entries = identified(messages)
    next = reset_active(transcript, entries)

    %{
      next
      | next_id: Enum.count(entries) + 1,
        branches: [],
        usage: TurnUsage.new(),
        pinned_ids: MapSet.new(),
        usage_revision: next.revision
    }
  end

  @doc "Advances `next_id` so subsequent entries never collide with recorded boundary IDs."
  @spec advance_next_id(t(), pos_integer()) :: t()
  def advance_next_id(%__MODULE__{next_id: current} = transcript, min_next_id)
      when is_integer(min_next_id) and min_next_id > 0 do
    if min_next_id > current,
      do: %{transcript | next_id: min_next_id},
      else: transcript
  end

  @doc "Records the timestamp at which Session published transcript changes."
  @spec touch(t(), DateTime.t()) :: t()
  def touch(%__MODULE__{} = transcript, %DateTime{} = changed_at) do
    touch_at(transcript, changed_at)
  end

  defp touch_at(%{last_changed_at: changed_at} = transcript, changed_at), do: transcript

  defp touch_at(transcript, changed_at) do
    revision = transcript.revision + 1
    %{transcript | last_changed_at: changed_at, revision: revision, timestamp_revision: revision}
  end

  @spec identified([TranscriptEntry.payload()]) :: [TranscriptEntry.t()]
  defp identified(messages) do
    Enum.with_index(messages, fn message, index -> TranscriptEntry.new(index + 1, message) end)
  end

  defp install_active(%{active: active} = transcript, active), do: transcript

  defp install_active(transcript, active) do
    %{transcript | active: active, revision: transcript.revision + 1}
  end

  defp reset_active(transcript, entries) do
    revision = transcript.revision + 1

    %{
      transcript
      | active: Active.new(entries, revision),
        generation: transcript.generation + 1,
        revision: revision,
        pin_changes: :gb_trees.empty(),
        pin_revisions: %{},
        active_thinking: nil,
        request_start: nil
    }
  end

  @spec stream_message(stream_kind(), String.t()) :: Message.t()
  defp stream_message(:assistant, text), do: Message.assistant(text)
  defp stream_message(:thinking, text), do: Message.thinking(text)

  @spec retain_branch_pins(MapSet.t(pos_integer()), [Branch.t()]) :: MapSet.t(pos_integer())
  defp retain_branch_pins(pins, branches) do
    if MapSet.size(pins) == 0 do
      pins
    else
      for branch <- branches,
          entry <- branch.entries,
          MapSet.member?(pins, entry.id),
          reduce: MapSet.new() do
        kept -> MapSet.put(kept, entry.id)
      end
    end
  end

  @spec snapshot_ids([Message.t()], term()) :: [term()]
  defp snapshot_ids([], _ids), do: []
  defp snapshot_ids(_messages, ids) when is_list(ids) and ids != [], do: ids
  defp snapshot_ids(messages, _ids), do: Enum.with_index(messages, fn _, index -> index + 1 end)

  @spec highest_candidate_id([term()], [Branch.t() | restore_branch()]) ::
          non_neg_integer()
  defp highest_candidate_id(message_ids, branches) do
    highest = Enum.reduce(message_ids, 0, &higher_id/2)
    Enum.reduce(branches, highest, &highest_branch_id/2)
  end

  @spec highest_branch_id(Branch.t() | restore_branch(), non_neg_integer()) :: non_neg_integer()
  defp highest_branch_id(%Branch{entries: entries}, highest) do
    Enum.reduce(entries, highest, fn entry, highest -> higher_id(entry.id, highest) end)
  end

  defp highest_branch_id({_name, messages, [], _created_at}, highest),
    do: max(highest, length(messages))

  defp highest_branch_id({_name, _messages, ids, _created_at}, highest) do
    Enum.reduce(ids, highest, &higher_id/2)
  end

  @spec higher_id(term(), non_neg_integer()) :: non_neg_integer()
  defp higher_id(id, highest) when is_integer(id) and id > highest, do: id
  defp higher_id(_id, highest), do: highest

  @spec normalize_messages(
          [TranscriptEntry.payload()],
          [term()],
          pos_integer(),
          TranscriptEntry.facts_by_id()
        ) :: {[TranscriptEntry.t()], pos_integer()}
  defp normalize_messages(messages, ids, next_id, facts \\ %{}) do
    {entries, next_id, _seen} =
      normalize_message_entries(messages, ids, next_id, %{}, [], facts)

    {Enum.reverse(entries), next_id}
  end

  @spec normalize_message_entries(
          [TranscriptEntry.payload()],
          [term()],
          pos_integer(),
          %{optional(pos_integer()) => true},
          [TranscriptEntry.t()],
          TranscriptEntry.facts_by_id()
        ) ::
          {[TranscriptEntry.t()], pos_integer(), %{optional(pos_integer()) => true}}
  defp normalize_message_entries([], _ids, next_id, seen, entries, _facts),
    do: {entries, next_id, seen}

  defp normalize_message_entries(
         [message | messages],
         [candidate | ids],
         next_id,
         seen,
         entries,
         facts
       ) do
    {id, next_id} = normalize_id(candidate, seen, next_id)
    seen = Map.put(seen, id, true)

    payload =
      case Map.fetch(facts, candidate) do
        {:ok, entry_facts} -> {TranscriptEntry.message(message), entry_facts}
        :error -> message
      end

    entry = TranscriptEntry.new(id, payload)
    normalize_message_entries(messages, ids, next_id, seen, [entry | entries], facts)
  end

  defp normalize_message_entries([message | messages], [], next_id, seen, entries, facts) do
    {id, next_id} = normalize_id(nil, seen, next_id)
    seen = Map.put(seen, id, true)
    entry = TranscriptEntry.new(id, message)
    normalize_message_entries(messages, [], next_id, seen, [entry | entries], facts)
  end

  @spec normalize_branches([Branch.t() | restore_branch()], pos_integer()) ::
          {[Branch.t()], pos_integer()}
  defp normalize_branches(branches, next_id) do
    Enum.map_reduce(branches, next_id, fn
      %Branch{} = branch, next ->
        normalize_branch(
          branch.name,
          Enum.map(branch.entries, &TranscriptEntry.payload/1),
          Branch.entry_ids(branch),
          branch.created_at,
          next
        )

      {name, messages, ids, created_at}, next ->
        normalize_branch(name, messages, ids, created_at, next)
    end)
  end

  @spec normalize_branch(
          String.t(),
          [TranscriptEntry.payload()],
          [term()],
          DateTime.t(),
          pos_integer()
        ) ::
          {Branch.t(), pos_integer()}
  defp normalize_branch(name, messages, [], created_at, next_id),
    do: {Branch.new(name, identified(messages), created_at), next_id}

  defp normalize_branch(name, messages, ids, created_at, next_id) do
    {entries, next_id} = normalize_messages(messages, ids, next_id)
    {Branch.new(name, entries, created_at), next_id}
  end

  @spec normalize_id(term(), %{optional(pos_integer()) => true}, pos_integer()) ::
          {pos_integer(), pos_integer()}
  defp normalize_id(candidate, local_ids, next_id)
       when is_integer(candidate) and candidate > 0 do
    if Map.has_key?(local_ids, candidate),
      do: {next_id, next_id + 1},
      else: {candidate, next_id}
  end

  defp normalize_id(_candidate, _local_ids, next_id), do: {next_id, next_id + 1}
end
