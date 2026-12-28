defmodule MingaAgent.Session.ContinuationCodec do
  @moduledoc """
  Explicit JSON-safe codec for the ReqLLM values in a durable continuation.

  The tagged term encoding preserves atom/string map keys, opaque provider
  blocks, reasoning signatures, inline binary attachments, and tool metadata.
  It never reconstructs a missing field from the display transcript.
  """

  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.Request
  alias MingaAgent.Session.PrefixStore
  alias MingaAgent.Session.TurnExecution
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Codec, as: OutputCodec
  alias MingaAgent.Tool.Output.Reference
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.ToolCall

  @version 4
  @legacy_version 2

  @typep decoded_checkpoint :: %{
           required(:version) => pos_integer(),
           required(:checkpoint_id) => String.t(),
           required(:request_id) => String.t(),
           required(:messages) => [Message.t()],
           required(:calls) => [Continuation.checkpoint_call()],
           required(:epoch_id) => PrefixStore.epoch_ref(),
           optional(:tail) => pos_integer(),
           optional(:steering) => [Message.t()],
           optional(:notice) => Message.t()
         }

  # Version-four structural tags must decode before their lazy-loaded owners run.
  # Provider payload atoms remain subject to the existing-atom safety contract.
  @prefix_atoms Map.new(
                  [
                    :version,
                    :instructions,
                    :schemas,
                    :prefixes,
                    :epochs,
                    :selected,
                    :name,
                    :description,
                    :parameter_schema,
                    :strict,
                    :provider_options,
                    :source,
                    :builtin,
                    :config,
                    :bundle,
                    :extension,
                    :local,
                    :selection_id,
                    :authentication,
                    :native_contract,
                    :kind,
                    :runtime_binding,
                    :account_id,
                    :source_id,
                    :api_key,
                    :gateway_token,
                    :connection_id,
                    :oauth,
                    :none,
                    :unknown,
                    :provider_owned,
                    :provider,
                    :tool_outcome,
                    :tool_outcome_reason,
                    :complete,
                    :denied,
                    :cancelled,
                    :error,
                    :approval_timeout,
                    :no_working_folder,
                    :codex_responses_exact_prefix_v1,
                    :minga_origin,
                    :job_notice,
                    :job_ids,
                    :label,
                    :filename,
                    :number,
                    :reference,
                    :sha256,
                    :media_type,
                    :byte_size,
                    :available?
                  ],
                  &{Atom.to_string(&1), &1}
                )

  @doc "Encodes the Session input queue with the same content fidelity as the provider continuation."
  @spec encode_pending_inputs(TurnExecution.pending_inputs()) :: map()
  def encode_pending_inputs({next, steering, follow_up, receipts}) do
    %{
      "next" => next,
      "steering" => Enum.map(steering, &encode_queue_input/1),
      "follow_up" => Enum.map(follow_up, &encode_queue_input/1),
      "receipts" =>
        Enum.map(receipts, fn {id, submission_id, kind, revision} ->
          [id, submission_id, Atom.to_string(kind), revision]
        end)
    }
  end

  @doc "Decodes admitted input without allowing malformed queue identities or payloads."
  @spec decode_pending_inputs(term()) :: {:ok, TurnExecution.pending_inputs()} | {:error, term()}
  def decode_pending_inputs(
        %{"next" => next, "steering" => steering, "follow_up" => follow_up} = data
      )
      when is_integer(next) and next > 0 and is_list(steering) and is_list(follow_up) do
    with {:ok, steering} <- decode_list(steering, &decode_queue_input/1),
         {:ok, follow_up} <- decode_list(follow_up, &decode_queue_input/1),
         {:ok, receipts} <- decode_queue_receipts(Map.get(data, "receipts", []), []),
         inputs = {next, steering, follow_up, receipts},
         true <- TurnExecution.valid_pending_inputs?(inputs) do
      {:ok, inputs}
    else
      _invalid -> {:error, :invalid_pending_inputs}
    end
  end

  def decode_pending_inputs(_invalid), do: {:error, :invalid_pending_inputs}

  @doc "Returns the saved attachments still owned by queued input, without decoding prompt content."
  @spec pending_input_references(term()) :: [Reference.t()]
  def pending_input_references(%{"steering" => steering, "follow_up" => follow_up})
      when is_list(steering) and is_list(follow_up) do
    for queue <- [steering, follow_up],
        [_id, _revision, content, attachments | _source] <- queue,
        reference <-
          attachment_references(attachments) ++ content_image_references(content),
        do: reference
  end

  def pending_input_references(_invalid), do: []

  @spec attachment_references(term()) :: [Reference.t()]
  defp attachment_references(attachments) do
    case DraftSnapshot.decode_attachments(attachments) do
      {:ok, decoded} ->
        for {_, _, _, _, {:snapshot, %Reference{} = reference}} <- decoded, do: reference

      _invalid ->
        []
    end
  end

  @spec content_image_references(term()) :: [Reference.t()]
  defp content_image_references(parts) when is_list(parts) do
    for %{"$" => "content_part", "metadata" => %{"$" => "map", "value" => entries}} <- parts,
        [%{"$" => "atom", "value" => "reference"}, encoded_ref] <- entries,
        {:ok, %Reference{} = reference} <- [decode_reference_term(encoded_ref)],
        do: reference
  end

  defp content_image_references(_content), do: []

  @spec encode_reference_term(Reference.t()) :: map()
  defp encode_reference_term(%Reference{} = reference) do
    %{
      "$" => "reference",
      "token" => reference.token,
      "media_type" => reference.media_type,
      "bytes" => reference.bytes,
      "items" => reference.items,
      "sha256" => reference.sha256
    }
  end

  @spec decode_reference_term(term()) :: {:ok, Reference.t()} | {:error, term()}
  defp decode_reference_term(%{
         "$" => "reference",
         "token" => token,
         "media_type" => media_type,
         "bytes" => bytes,
         "items" => items,
         "sha256" => sha256
       }) do
    Reference.new(
      token: token,
      media_type: media_type,
      bytes: bytes,
      items: items,
      sha256: sha256
    )
  end

  defp decode_reference_term(_other), do: {:error, :invalid_continuation_reference}

  @spec encode_queue_input(TurnExecution.queued_input()) :: list()
  defp encode_queue_input({id, revision, content, attachments, nil}),
    do: [id, revision, encode_term(content), DraftSnapshot.encode_attachments(attachments)]

  defp encode_queue_input({id, revision, content, attachments, source}),
    do: [
      id,
      revision,
      encode_term(content),
      DraftSnapshot.encode_attachments(attachments),
      source
    ]

  @spec decode_queue_input(term()) :: {:ok, TurnExecution.queued_input()} | {:error, term()}
  defp decode_queue_input([id, revision, content, attachments]),
    do: decode_queue_input([id, revision, content, attachments, nil])

  defp decode_queue_input([id, revision, content, attachments, source]) do
    with {:ok, decoded_content} <- decode_term(content),
         {:ok, decoded_attachments} <- DraftSnapshot.decode_attachments(attachments) do
      {:ok, {id, revision, decoded_content, decoded_attachments, source}}
    end
  end

  defp decode_queue_input(_invalid), do: {:error, :invalid_pending_inputs}

  @spec decode_queue_receipts(term(), [TurnExecution.queue_receipt()]) ::
          {:ok, [TurnExecution.queue_receipt()]} | :invalid
  defp decode_queue_receipts([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_queue_receipts([[id, submission_id, kind, revision] | rest], acc)
       when is_integer(id) and is_binary(submission_id) and kind in ["steering", "follow_up"] and
              is_integer(revision) and revision > 0 do
    kind = if kind == "steering", do: :steering, else: :follow_up
    decode_queue_receipts(rest, [{id, submission_id, kind, revision} | acc])
  end

  defp decode_queue_receipts(_invalid, _acc), do: :invalid

  @doc "Encodes a continuation boundary and any in-flight effect checkpoint into JSON-safe values."
  @spec encode(Continuation.t()) :: map()
  def encode(%Continuation{} = continuation) do
    %{
      "version" => @version,
      "revision" => continuation.revision,
      "durable_revision" => continuation.durable_revision,
      "next_boundary_id" => continuation.next_boundary_id,
      "provenance" => Atom.to_string(continuation.provenance),
      "prefixes" => encode_term(PrefixStore.dump(continuation.prefixes)),
      "messages" => Enum.map(continuation.messages, &encode_term/1),
      "active_request" => encode_request(continuation.active_request),
      "tool_checkpoint" => encode_checkpoint(continuation.tool_checkpoint),
      "boundaries" => Enum.map(continuation.boundaries, &encode_boundary/1),
      "branches" =>
        Map.new(continuation.branch_messages, fn {name, snapshot} ->
          {name,
           %{
             "messages" => Enum.map(snapshot.messages, &encode_term/1),
             "boundaries" => Enum.map(snapshot.boundaries, &encode_boundary/1),
             "revision" => snapshot.revision,
             "epoch_id" => encode_term(Map.get(snapshot, :epoch_id, :unknown))
           }}
        end)
    }
  end

  @doc "Decodes the current lossless format and the previous one-way-import format."
  @spec decode(map()) :: {:ok, Continuation.t()} | {:error, term()}
  def decode(%{"version" => version}) when version not in [@legacy_version, 3, @version],
    do: {:error, {:unknown_continuation_version, version}}

  def decode(
        %{
          "version" => version,
          "provenance" => provenance,
          "messages" => messages,
          "active_request" => active_request,
          "tool_checkpoint" => tool_checkpoint,
          "boundaries" => boundaries,
          "branches" => branches,
          "revision" => revision,
          "durable_revision" => durable_revision
        } = encoded
      ) do
    with :ok <- validate_version_tags(encoded, version),
         :ok <- validate_current_epoch_fields(encoded, version),
         {:ok, next_boundary_id_opt} <- decode_next_boundary_id(encoded),
         {:ok, prefixes} <- decode_prefixes(encoded, version),
         {:ok, provenance} <- decode_provenance(provenance),
         {:ok, messages} <- decode_terms(messages),
         {:ok, active_request} <- decode_request(active_request, prefixes),
         {:ok, tool_checkpoint} <- decode_checkpoint(tool_checkpoint),
         {:ok, boundaries} <- decode_boundaries(boundaries),
         legacy_boundaries? = legacy_boundary_writer?(encoded, version),
         {:ok, branches} <- decode_branches(branches, legacy_boundaries?) do
      boundaries = migrate_legacy_boundaries(boundaries, messages, revision, legacy_boundaries?)

      tool_checkpoint =
        fill_legacy_checkpoint_tail(tool_checkpoint, boundaries, branches, active_request)

      restore_opts =
        [active_request: active_request, prefixes: prefixes] ++ next_boundary_id_opt

      Continuation.restore(
        messages,
        revision,
        durable_revision,
        boundaries,
        branches,
        provenance,
        tool_checkpoint,
        restore_opts
      )
    end
  end

  def decode(_encoded), do: {:error, :invalid_continuation}

  # The pre-allocator v4 writer emitted none of these fields. A partial current
  # record is not eligible for boundary migration.
  @spec legacy_boundary_writer?(map(), pos_integer()) :: boolean()
  defp legacy_boundary_writer?(
         %{"branches" => branches, "tool_checkpoint" => checkpoint} = record,
         @version
       )
       when is_map(branches) and not is_map_key(record, "next_boundary_id") and
              (is_nil(checkpoint) or not is_map_key(checkpoint, "tail")) do
    Enum.all?(branches, fn
      {_name, %{} = snapshot} -> not Map.has_key?(snapshot, "revision")
      _invalid -> false
    end)
  end

  defp legacy_boundary_writer?(_record, _version), do: false

  @spec migrate_legacy_boundaries([Continuation.boundary()], [term()], term(), boolean()) ::
          [Continuation.boundary()]
  defp migrate_legacy_boundaries(boundaries, messages, revision, true) do
    if repeated_boundary_id?(boundaries) and
         valid_legacy_boundaries?(boundaries, length(messages), revision, nil) do
      # The old branch_at lookup used Enum.find on this ordered list, so the
      # first boundary was the established target. Only the later target was
      # unreachable; its canonical messages are still part of the snapshot.
      Enum.dedup_by(boundaries, & &1.transcript_id)
    else
      boundaries
    end
  end

  defp migrate_legacy_boundaries(boundaries, _messages, _revision, false), do: boundaries

  @spec repeated_boundary_id?([Continuation.boundary()]) :: boolean()
  defp repeated_boundary_id?([%{transcript_id: id}, %{transcript_id: id} | _rest]), do: true
  defp repeated_boundary_id?([_boundary | rest]), do: repeated_boundary_id?(rest)
  defp repeated_boundary_id?([]), do: false

  # Do not erase evidence of invalid counts, revisions, ordering or epoch
  # references. The early-Stop pair refers to two prefixes under the same epoch.
  @spec valid_legacy_boundaries?(
          [Continuation.boundary()],
          non_neg_integer(),
          term(),
          Continuation.boundary() | nil
        ) :: boolean()
  defp valid_legacy_boundaries?([], _message_count, _revision, _previous), do: true

  defp valid_legacy_boundaries?([boundary | rest], message_count, revision, previous) do
    boundary.message_count > 0 and boundary.message_count <= message_count and
      boundary.revision > 0 and boundary.revision <= revision and
      (is_nil(previous) or
         (boundary.message_count >= previous.message_count and
            boundary.revision > previous.revision and
            (boundary.transcript_id > previous.transcript_id or
               (boundary.transcript_id == previous.transcript_id and
                  boundary.epoch_id == previous.epoch_id)))) and
      valid_legacy_boundaries?(rest, message_count, revision, boundary)
  end

  @spec decode_next_boundary_id(map()) ::
          {:ok, [{:next_boundary_id, pos_integer()}]} | {:error, :invalid_next_boundary_id}
  defp decode_next_boundary_id(%{"next_boundary_id" => next_id})
       when is_integer(next_id) and next_id > 0,
       do: {:ok, [next_boundary_id: next_id]}

  defp decode_next_boundary_id(%{"next_boundary_id" => _invalid}),
    do: {:error, :invalid_next_boundary_id}

  defp decode_next_boundary_id(_encoded), do: {:ok, []}

  @spec fill_legacy_checkpoint_tail(
          decoded_checkpoint() | nil,
          [Continuation.boundary()],
          %{String.t() => Continuation.branch_snapshot()},
          term()
        ) :: Continuation.tool_checkpoint() | nil
  defp fill_legacy_checkpoint_tail(nil, _boundaries, _branches, _active_request), do: nil

  defp fill_legacy_checkpoint_tail(%{tail: _tail} = checkpoint, _boundaries, _branches, _req),
    do: checkpoint

  defp fill_legacy_checkpoint_tail(checkpoint, boundaries, branches, active_request) do
    branch_max =
      Enum.reduce(branches, max_boundary_id(boundaries, 0), fn {_name, snapshot}, acc ->
        max_boundary_id(snapshot.boundaries, acc)
      end)

    request_turn_id =
      case active_request do
        %{turn_id: turn_id} when is_integer(turn_id) -> turn_id
        _other -> 0
      end

    Map.put(checkpoint, :tail, max(branch_max, request_turn_id) + 1)
  end

  @spec max_boundary_id([Continuation.boundary()], non_neg_integer()) :: non_neg_integer()
  defp max_boundary_id(boundaries, floor),
    do: Enum.reduce(boundaries, floor, fn %{transcript_id: id}, acc -> max(acc, id) end)

  @spec validate_version_tags(map(), pos_integer()) :: :ok | {:error, :invalid_continuation}
  defp validate_version_tags(encoded, @legacy_version) do
    if output_tag?(encoded), do: {:error, :invalid_continuation}, else: :ok
  end

  defp validate_version_tags(_encoded, version) when version in [3, @version], do: :ok

  @spec output_tag?(term()) :: boolean()
  defp output_tag?(%{"$" => "output"}), do: true
  defp output_tag?(value) when is_map(value), do: Enum.any?(Map.values(value), &output_tag?/1)
  defp output_tag?(value) when is_list(value), do: Enum.any?(value, &output_tag?/1)
  defp output_tag?(_value), do: false

  @spec decode_prefixes(map(), pos_integer()) :: {:ok, PrefixStore.t()} | {:error, term()}
  defp decode_prefixes(encoded, @version) do
    with {:ok, data} <- decode_term(Map.get(encoded, "prefixes")),
         do: PrefixStore.restore(data)
  end

  defp decode_prefixes(_encoded, _legacy), do: {:ok, PrefixStore.new()}

  @spec validate_current_epoch_fields(map(), pos_integer()) :: :ok | {:error, term()}
  defp validate_current_epoch_fields(
         %{"boundaries" => boundaries, "branches" => branches} = encoded,
         @version
       )
       when is_list(boundaries) and is_map(branches) do
    if epoch_field_present?(encoded["active_request"]) and
         epoch_field_present?(encoded["tool_checkpoint"]) and
         Enum.all?(boundaries, &epoch_field_present?/1) and
         branch_epoch_fields_present?(:maps.iterator(branches)) do
      :ok
    else
      {:error, :missing_prefix_epoch}
    end
  end

  defp validate_current_epoch_fields(_encoded, @version),
    do: {:error, :invalid_prefix_epoch_structure}

  defp validate_current_epoch_fields(_encoded, _legacy), do: :ok

  @spec epoch_field_present?(term()) :: boolean()
  defp epoch_field_present?(nil), do: true
  defp epoch_field_present?(%{"epoch_id" => _}), do: true
  defp epoch_field_present?(_subject), do: false

  # Use the iterator so a failed check can stop without materializing the map entries.
  @spec branch_epoch_fields_present?(:maps.iterator()) :: boolean()
  defp branch_epoch_fields_present?(iterator) do
    case :maps.next(iterator) do
      :none ->
        true

      {_name, %{"epoch_id" => _, "boundaries" => boundaries}, rest} when is_list(boundaries) ->
        Enum.all?(boundaries, &epoch_field_present?/1) and branch_epoch_fields_present?(rest)

      _invalid ->
        false
    end
  end

  @spec decode_epoch(map()) :: {:ok, PrefixStore.epoch_ref()} | {:error, term()}
  defp decode_epoch(encoded) do
    case decode_term(Map.get(encoded, "epoch_id", encode_term(:unknown))) do
      {:ok, :unknown} -> {:ok, :unknown}
      {:ok, id} when is_binary(id) -> {:ok, id}
      _invalid -> {:error, :invalid_prefix_epoch}
    end
  end

  @doc "Returns the unique retained references reachable anywhere in a validated encoded continuation."
  @spec references(map()) :: [Reference.t()]
  def references(encoded) when is_map(encoded) do
    encoded
    |> term_references()
    |> Enum.uniq_by(& &1.token)
  end

  def references(_encoded), do: []

  @spec term_references(term()) :: [Reference.t()]
  defp term_references(%{"$" => "output", "value" => encoded}) do
    case OutputCodec.decode(encoded) do
      {:ok, output} -> Output.references(output)
      {:error, _reason} -> []
    end
  end

  defp term_references(value) when is_map(value) do
    value
    |> Map.values()
    |> Enum.flat_map(&term_references/1)
  end

  defp term_references(value) when is_list(value), do: Enum.flat_map(value, &term_references/1)
  defp term_references(_value), do: []

  @spec encode_request(Request.t() | nil) :: map() | nil
  defp encode_request(nil), do: nil

  defp encode_request(%Request{} = request) do
    %{
      "version" => request.version,
      "request_id" => request.request_id,
      "turn_id" => request.turn_id,
      "conversation_revision" => request.conversation_revision,
      "messages" => Enum.map(request.messages, &encode_term/1),
      "epoch_id" => encode_term(request.epoch_id)
    }
  end

  @spec decode_request(term(), PrefixStore.t()) :: {:ok, Request.t() | nil} | {:error, term()}
  defp decode_request(nil, _prefixes), do: {:ok, nil}

  defp decode_request(
         %{
           "version" => 1,
           "request_id" => request_id,
           "turn_id" => turn_id,
           "conversation_revision" => conversation_revision,
           "messages" => encoded_messages
         } = encoded,
         prefixes
       )
       when is_binary(request_id) and is_integer(turn_id) and turn_id > 0 and
              is_integer(conversation_revision) and conversation_revision >= 0 do
    with {:ok, messages} <- decode_terms(encoded_messages),
         {:ok, epoch_id} <- decode_epoch(encoded),
         true <- PrefixStore.known?(prefixes, epoch_id) or {:error, :dangling_prefix_epoch} do
      prefix = PrefixStore.resolve(prefixes, epoch_id)
      {:ok, Request.new(request_id, turn_id, conversation_revision, messages, prefix)}
    end
  end

  defp decode_request(_request, _prefixes), do: {:error, :invalid_active_request}

  @spec encode_checkpoint(Continuation.tool_checkpoint() | nil) :: map() | nil
  defp encode_checkpoint(nil), do: nil

  defp encode_checkpoint(checkpoint) do
    fields =
      %{
        "version" => checkpoint.version,
        "checkpoint_id" => checkpoint.checkpoint_id,
        "request_id" => checkpoint.request_id,
        "messages" => Enum.map(checkpoint.messages, &encode_term/1),
        "calls" => Enum.map(checkpoint.calls, &encode_checkpoint_call/1),
        "epoch_id" => encode_term(Map.get(checkpoint, :epoch_id, :unknown))
      }
      |> put_encoded_tail(checkpoint)

    case checkpoint do
      %{version: 2, steering: steering} ->
        fields |> Map.put("steering", encode_term(steering)) |> put_encoded_notice(checkpoint)

      %{version: 1} ->
        fields
    end
  end

  @spec put_encoded_tail(map(), map()) :: map()
  defp put_encoded_tail(fields, %{tail: tail}) when is_integer(tail),
    do: Map.put(fields, "tail", tail)

  defp put_encoded_tail(fields, _checkpoint), do: fields

  @spec put_encoded_notice(map(), Continuation.tool_checkpoint()) :: map()
  defp put_encoded_notice(fields, %{notice: notice}),
    do: Map.put(fields, "notice", encode_term(notice))

  defp put_encoded_notice(fields, _checkpoint), do: fields

  @spec encode_checkpoint_call(Continuation.checkpoint_call()) :: map()
  defp encode_checkpoint_call(call) do
    %{
      "tool_call_id" => call.tool_call_id,
      "name" => call.name,
      "arguments" => encode_term(call.arguments),
      "status" => encode_checkpoint_status(call.status)
    }
  end

  @spec encode_checkpoint_status(Continuation.tool_call_status()) :: map()
  defp encode_checkpoint_status(:pending), do: %{"kind" => "pending"}
  defp encode_checkpoint_status(:admitted), do: %{"kind" => "admitted"}

  defp encode_checkpoint_status({:completed, result_message}),
    do: %{"kind" => "completed", "result_message" => encode_term(result_message)}

  @spec decode_checkpoint(term()) ::
          {:ok, decoded_checkpoint() | nil} | {:error, term()}
  defp decode_checkpoint(nil), do: {:ok, nil}

  defp decode_checkpoint(
         %{
           "version" => version,
           "checkpoint_id" => checkpoint_id,
           "request_id" => request_id,
           "messages" => encoded_messages,
           "calls" => encoded_calls
         } = encoded
       )
       when version in [1, 2] and is_binary(checkpoint_id) and is_binary(request_id) and
              is_list(encoded_calls) do
    with {:ok, messages} <- decode_terms(encoded_messages),
         {:ok, calls} <- decode_list(encoded_calls, &decode_checkpoint_call/1),
         {:ok, epoch_id} <- decode_epoch(encoded),
         {:ok, tail_opt} <- decode_checkpoint_tail(encoded) do
      checkpoint =
        %{
          version: version,
          checkpoint_id: checkpoint_id,
          request_id: request_id,
          messages: messages,
          calls: calls,
          epoch_id: epoch_id
        }
        |> Map.merge(tail_opt)

      decode_checkpoint_steering(checkpoint, encoded)
    end
  end

  defp decode_checkpoint(%{"version" => version}),
    do: {:error, {:unknown_tool_checkpoint_version, version}}

  defp decode_checkpoint(_checkpoint), do: {:error, :invalid_tool_checkpoint}

  @spec decode_checkpoint_tail(map()) :: {:ok, map()} | {:error, :invalid_tool_checkpoint}
  defp decode_checkpoint_tail(%{"tail" => tail}) when is_integer(tail) and tail > 0,
    do: {:ok, %{tail: tail}}

  defp decode_checkpoint_tail(%{"tail" => _invalid}),
    do: {:error, :invalid_tool_checkpoint}

  defp decode_checkpoint_tail(_encoded), do: {:ok, %{}}

  @spec decode_checkpoint_steering(decoded_checkpoint(), map()) ::
          {:ok, decoded_checkpoint()} | {:error, :invalid_steering}
  defp decode_checkpoint_steering(%{version: 1} = checkpoint, encoded)
       when not is_map_key(encoded, "steering") and not is_map_key(encoded, "notice"),
       do: {:ok, checkpoint}

  defp decode_checkpoint_steering(%{version: 2} = checkpoint, %{"steering" => encoded} = fields) do
    with {:ok, steering} <- decode_terms(encoded),
         {:ok, checkpoint} <- decode_checkpoint_notice(checkpoint, fields) do
      {:ok, Map.put(checkpoint, :steering, steering)}
    else
      {:error, _reason} -> {:error, :invalid_steering}
    end
  end

  defp decode_checkpoint_steering(_checkpoint, _encoded), do: {:error, :invalid_steering}

  # Continuation validates the decoded notice when it restores the checkpoint.
  @spec decode_checkpoint_notice(decoded_checkpoint(), map()) ::
          {:ok, decoded_checkpoint()} | {:error, term()}
  defp decode_checkpoint_notice(checkpoint, %{"notice" => encoded}) do
    with {:ok, notice} <- decode_term(encoded), do: {:ok, Map.put(checkpoint, :notice, notice)}
  end

  defp decode_checkpoint_notice(checkpoint, _fields), do: {:ok, checkpoint}

  @spec decode_checkpoint_call(term()) ::
          {:ok, Continuation.checkpoint_call()} | {:error, term()}
  defp decode_checkpoint_call(%{
         "tool_call_id" => tool_call_id,
         "name" => name,
         "arguments" => encoded_arguments,
         "status" => encoded_status
       })
       when is_binary(tool_call_id) and is_binary(name) do
    with {:ok, arguments} when is_map(arguments) <- decode_term(encoded_arguments),
         {:ok, status} <- decode_checkpoint_status(encoded_status) do
      {:ok, %{tool_call_id: tool_call_id, name: name, arguments: arguments, status: status}}
    else
      {:ok, _not_a_map} -> {:error, :invalid_checkpoint_arguments}
      {:error, _reason} = error -> error
    end
  end

  defp decode_checkpoint_call(_call), do: {:error, :invalid_checkpoint_call}

  @spec decode_checkpoint_status(term()) ::
          {:ok, Continuation.tool_call_status()} | {:error, term()}
  defp decode_checkpoint_status(%{"kind" => "pending"}), do: {:ok, :pending}
  defp decode_checkpoint_status(%{"kind" => "admitted"}), do: {:ok, :admitted}

  defp decode_checkpoint_status(%{
         "kind" => "completed",
         "result_message" => encoded_result
       }) do
    case decode_term(encoded_result) do
      {:ok, %Message{} = result_message} -> {:ok, {:completed, result_message}}
      {:ok, _not_a_message} -> {:error, :invalid_checkpoint_result}
      {:error, _reason} = error -> error
    end
  end

  defp decode_checkpoint_status(_status), do: {:error, :invalid_checkpoint_status}

  @spec decode_provenance(term()) ::
          {:ok, Continuation.provenance()} | {:error, :invalid_continuation_provenance}
  defp decode_provenance("lossless"), do: {:ok, :lossless}
  defp decode_provenance("legacy_reconstructed"), do: {:ok, :legacy_reconstructed}
  defp decode_provenance(_provenance), do: {:error, :invalid_continuation_provenance}

  @spec encode_boundary(Continuation.boundary()) :: map()
  defp encode_boundary(boundary) do
    %{
      "transcript_id" => boundary.transcript_id,
      "message_count" => boundary.message_count,
      "revision" => boundary.revision,
      "epoch_id" => encode_term(Map.get(boundary, :epoch_id, :unknown))
    }
  end

  @spec decode_boundaries(term()) :: {:ok, [Continuation.boundary()]} | {:error, term()}
  defp decode_boundaries(boundaries) when is_list(boundaries) do
    decode_list(boundaries, &decode_boundary/1)
  end

  defp decode_boundaries(_boundaries), do: {:error, :invalid_continuation_boundaries}

  @spec decode_boundary(term()) :: {:ok, Continuation.boundary()} | {:error, term()}
  defp decode_boundary(
         %{
           "transcript_id" => transcript_id,
           "message_count" => message_count,
           "revision" => revision
         } = encoded
       )
       when is_integer(transcript_id) and transcript_id > 0 and is_integer(message_count) and
              message_count >= 0 and is_integer(revision) and revision >= 0 do
    with {:ok, epoch_id} <- decode_epoch(encoded) do
      {:ok,
       %{
         transcript_id: transcript_id,
         message_count: message_count,
         revision: revision,
         epoch_id: epoch_id
       }}
    end
  end

  defp decode_boundary(_boundary), do: {:error, :invalid_continuation_boundary}

  @spec decode_branches(term(), boolean()) ::
          {:ok, %{String.t() => Continuation.branch_snapshot()}} | {:error, term()}
  defp decode_branches(branches, legacy_boundaries?) when is_map(branches) do
    Enum.reduce_while(branches, {:ok, %{}}, fn
      {name, %{"messages" => encoded_messages, "boundaries" => encoded_boundaries} = encoded},
      {:ok, acc}
      when is_binary(name) ->
        with {:ok, messages} <- decode_terms(encoded_messages),
             {:ok, boundaries} <- decode_boundaries(encoded_boundaries),
             {:ok, branch_revision} <- decode_branch_revision(encoded, boundaries),
             {:ok, epoch_id} <- decode_epoch(encoded) do
          boundaries =
            migrate_legacy_boundaries(boundaries, messages, branch_revision, legacy_boundaries?)

          snapshot = %{
            messages: messages,
            boundaries: boundaries,
            revision: branch_revision,
            epoch_id: epoch_id
          }

          {:cont, {:ok, Map.put(acc, name, snapshot)}}
        else
          {:error, _reason} = error -> {:halt, error}
        end

      _entry, _acc ->
        {:halt, {:error, :invalid_continuation_branches}}
    end)
  end

  defp decode_branches(_branches, _legacy_boundaries?),
    do: {:error, :invalid_continuation_branches}

  @spec decode_branch_revision(map(), [Continuation.boundary()]) ::
          {:ok, pos_integer()} | {:error, :invalid_continuation_branches}
  defp decode_branch_revision(%{"revision" => rev}, _boundaries)
       when is_integer(rev) and rev > 0,
       do: {:ok, rev}

  defp decode_branch_revision(%{"revision" => _invalid}, _boundaries),
    do: {:error, :invalid_continuation_branches}

  defp decode_branch_revision(_encoded, boundaries) do
    max_rev =
      Enum.reduce(boundaries, 1, fn
        %{revision: boundary_rev}, acc when is_integer(boundary_rev) -> max(boundary_rev, acc)
        _other, acc -> acc
      end)

    {:ok, max_rev}
  end

  @spec encode_term(term()) :: term()
  defp encode_term(%Output{} = output) do
    %{"$" => "output", "value" => OutputCodec.encode(output)}
  end

  defp encode_term(%Message{} = message) do
    %{
      "$" => "message",
      "role" => encode_term(message.role),
      "content" => encode_term(message.content),
      "name" => encode_term(message.name),
      "tool_call_id" => encode_term(message.tool_call_id),
      "tool_calls" => encode_term(message.tool_calls),
      "metadata" => encode_term(message.metadata),
      "reasoning_details" => encode_term(message.reasoning_details)
    }
  end

  defp encode_term(%ContentPart{} = part) do
    %{
      "$" => "content_part",
      "type" => encode_term(part.type),
      "text" => encode_term(part.text),
      "url" => encode_term(part.url),
      "data" => encode_term(part.data),
      "file_id" => encode_term(part.file_id),
      "media_type" => encode_term(part.media_type),
      "filename" => encode_term(part.filename),
      "metadata" => encode_term(part.metadata)
    }
  end

  defp encode_term(%ReasoningDetails{} = detail) do
    %{
      "$" => "reasoning",
      "text" => encode_term(detail.text),
      "signature" => encode_term(detail.signature),
      "encrypted" => detail.encrypted?,
      "provider" => encode_term(detail.provider),
      "format" => encode_term(detail.format),
      "index" => detail.index,
      "provider_data" => encode_term(detail.provider_data)
    }
  end

  defp encode_term(%ToolCall{} = tool_call) do
    %{
      "$" => "tool_call",
      "id" => encode_term(tool_call.id),
      "type" => encode_term(tool_call.type),
      "function" => encode_term(tool_call.function)
    }
  end

  defp encode_term(value) when is_binary(value) do
    if String.valid?(value) do
      %{"$" => "string", "value" => value}
    else
      %{"$" => "binary", "value" => Base.encode64(value)}
    end
  end

  defp encode_term(value) when is_atom(value),
    do: %{"$" => "atom", "value" => Atom.to_string(value)}

  defp encode_term(value) when is_tuple(value),
    do: %{"$" => "tuple", "value" => value |> Tuple.to_list() |> Enum.map(&encode_term/1)}

  defp encode_term(%Reference{} = reference), do: encode_reference_term(reference)

  defp encode_term(value) when is_map(value) do
    entries = Enum.map(value, fn {key, item} -> [encode_term(key), encode_term(item)] end)
    %{"$" => "map", "value" => entries}
  end

  defp encode_term(value) when is_list(value), do: Enum.map(value, &encode_term/1)
  defp encode_term(value) when is_number(value) or is_boolean(value) or is_nil(value), do: value

  @spec decode_terms(term()) :: {:ok, [term()]} | {:error, term()}
  defp decode_terms(values) when is_list(values), do: decode_list(values, &decode_term/1)
  defp decode_terms(_values), do: {:error, :invalid_continuation_messages}

  @spec decode_term(term()) :: {:ok, term()} | {:error, term()}
  defp decode_term(%{"$" => "output", "value" => encoded}) do
    OutputCodec.decode(encoded)
  end

  defp decode_term(%{"$" => "message"} = value) do
    with {:ok, role} <- decode_term(value["role"]),
         {:ok, content} <- decode_term(value["content"]),
         {:ok, name} <- decode_term(value["name"]),
         {:ok, tool_call_id} <- decode_term(value["tool_call_id"]),
         {:ok, tool_calls} <- decode_term(value["tool_calls"]),
         {:ok, metadata} <- decode_term(value["metadata"]),
         {:ok, reasoning_details} <- decode_term(value["reasoning_details"]) do
      {:ok,
       %Message{
         role: role,
         content: content,
         name: name,
         tool_call_id: tool_call_id,
         tool_calls: tool_calls,
         metadata: metadata,
         reasoning_details: reasoning_details
       }}
    end
  end

  defp decode_term(%{"$" => "content_part"} = value) do
    with {:ok, type} <- decode_term(value["type"]),
         {:ok, text} <- decode_term(value["text"]),
         {:ok, url} <- decode_term(value["url"]),
         {:ok, data} <- decode_term(value["data"]),
         {:ok, file_id} <- decode_term(value["file_id"]),
         {:ok, media_type} <- decode_term(value["media_type"]),
         {:ok, filename} <- decode_term(value["filename"]),
         {:ok, metadata} <- decode_term(value["metadata"]) do
      {:ok,
       %ContentPart{
         type: type,
         text: text,
         url: url,
         data: data,
         file_id: file_id,
         media_type: media_type,
         filename: filename,
         metadata: metadata
       }}
    end
  end

  defp decode_term(%{"$" => "reasoning"} = value) do
    with {:ok, text} <- decode_term(value["text"]),
         {:ok, signature} <- decode_term(value["signature"]),
         {:ok, provider} <- decode_term(value["provider"]),
         {:ok, format} <- decode_term(value["format"]),
         {:ok, provider_data} <- decode_term(value["provider_data"]) do
      {:ok,
       %ReasoningDetails{
         text: text,
         signature: signature,
         encrypted?: value["encrypted"] == true,
         provider: provider,
         format: format,
         index: value["index"] || 0,
         provider_data: provider_data
       }}
    end
  end

  defp decode_term(%{"$" => "tool_call"} = value) do
    with {:ok, id} <- decode_term(value["id"]),
         {:ok, type} <- decode_term(value["type"]),
         {:ok, function} <- decode_term(value["function"]) do
      {:ok, %ToolCall{id: id, type: type, function: function}}
    end
  end

  defp decode_term(%{"$" => "string", "value" => value}) when is_binary(value), do: {:ok, value}

  defp decode_term(%{"$" => "binary", "value" => value}) when is_binary(value) do
    case Base.decode64(value) do
      {:ok, binary} -> {:ok, binary}
      :error -> {:error, :invalid_continuation_binary}
    end
  end

  defp decode_term(%{"$" => "atom", "value" => value}) when is_binary(value) do
    case Map.fetch(@prefix_atoms, value) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:ok, String.to_existing_atom(value)}
    end
  rescue
    ArgumentError -> {:error, {:unknown_continuation_atom, value}}
  end

  defp decode_term(%{"$" => "tuple", "value" => values}) when is_list(values) do
    with {:ok, items} <- decode_list(values, &decode_term/1), do: {:ok, List.to_tuple(items)}
  end

  defp decode_term(%{"$" => "reference"} = value), do: decode_reference_term(value)

  defp decode_term(%{"$" => "map", "value" => entries}) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn
      [encoded_key, encoded_value], {:ok, acc} ->
        with {:ok, key} <- decode_term(encoded_key),
             {:ok, value} <- decode_term(encoded_value) do
          {:cont, {:ok, Map.put(acc, key, value)}}
        else
          {:error, _reason} = error -> {:halt, error}
        end

      _entry, _acc ->
        {:halt, {:error, :invalid_continuation_map}}
    end)
  end

  defp decode_term(values) when is_list(values), do: decode_list(values, &decode_term/1)

  defp decode_term(value) when is_number(value) or is_boolean(value) or is_nil(value),
    do: {:ok, value}

  defp decode_term(_value), do: {:error, :invalid_continuation_term}

  @spec decode_list([term()], (term() -> {:ok, term()} | {:error, term()})) ::
          {:ok, [term()]} | {:error, term()}
  defp decode_list(values, decoder) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case decoder.(value) do
        {:ok, decoded} -> {:cont, {:ok, [decoded | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      {:error, _reason} = error -> error
    end
  end
end
