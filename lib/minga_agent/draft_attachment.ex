defmodule MingaAgent.DraftAttachment do
  @moduledoc "Captures and reads immutable text for an explicit composer attachment."

  alias MingaAgent.ArtifactStore
  alias MingaAgent.ArtifactStore.Capture
  alias MingaAgent.ArtifactStore.CaptureSpec
  alias MingaAgent.ArtifactStore.Fetched
  alias MingaAgent.ArtifactStore.Stored
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.ModelSelection
  alias MingaAgent.ModelSelection.Policy.Limits
  alias MingaAgent.TokenEstimator
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.Tool.Output.Reference
  alias ReqLLM.Message.ContentPart

  @max_bytes 32_768
  @append_bytes 65_536
  @media_type "text/plain"
  @max_batch_entries 128
  @max_batch_bytes 1_048_576

  @doc "Maximum total retained text resolved for one attached prompt."
  @spec max_batch_bytes() :: pos_integer()
  def max_batch_bytes, do: @max_batch_bytes

  @doc "Checks a complete ordered batch before staging any artifact."
  @spec validate_text_batch([text_snapshot()]) :: :ok | {:error, term()}
  def validate_text_batch(snapshots) do
    snapshots
    |> Enum.reduce_while({0, 0}, fn
      {kind, source, label, text}, {count, bytes}
      when kind in [:selection, :buffer, :file, :diagnostics] and
             is_binary(text) and byte_size(text) in 1..@max_bytes ->
        cond do
          count == @max_batch_entries or bytes + byte_size(text) > @max_batch_bytes ->
            {:halt, {:error, :draft_attachments_too_large}}

          not (valid_label?(source) and valid_label?(label) and String.valid?(text)) ->
            {:halt, {:error, :invalid_attachment_text}}

          true ->
            {:cont, {count + 1, bytes + byte_size(text)}}
        end

      _, _ ->
        {:halt, {:error, :invalid_attachment_text}}
    end)
    |> case do
      {:error, _} = error -> error
      {_, _} -> :ok
    end
  end

  @spec valid_label?(term()) :: boolean()
  defp valid_label?(value),
    do: is_binary(value) and byte_size(value) in 1..4096 and String.valid?(value)

  @doc "Returns the maximum exact text payload admitted for one snapshot."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @type identity :: {String.t(), String.t()}
  @type text_snapshot :: {DraftSnapshot.source_kind(), String.t(), String.t(), String.t()}
  @type text_file_refusal ::
          :not_found
          | :directory
          | :empty
          | :binary
          | {:too_large, non_neg_integer(), pos_integer()}
          | {:unreadable, String.t()}

  @doc """
  Reads and validates an eligible UTF-8 text file for composer snapshot attachment.

  Calls `Minga.SecureFile.read/2` directly so symlinks, directories, special files, and oversized files are rejected without a TOCTOU pre-check. Empty files, NUL-containing files, and invalid UTF-8 are refused rather than converted to references or binary uploads.
  """
  @spec read_text_file(String.t()) :: {:ok, text_snapshot()} | {:error, text_file_refusal()}
  def read_text_file(path) when is_binary(path) do
    case Minga.SecureFile.read(path, @max_bytes) do
      {:ok, ""} ->
        {:error, :empty}

      {:ok, bytes} ->
        validate_utf8_text_file(path, bytes)

      {:error, reason} ->
        {:error, translate_text_file_error(reason)}
    end
  end

  @spec validate_utf8_text_file(String.t(), binary()) ::
          {:ok, text_snapshot()} | {:error, :binary}
  defp validate_utf8_text_file(path, bytes) do
    if String.valid?(bytes) and :binary.match(bytes, <<0>>) == :nomatch do
      {:ok, {:file, path, Path.basename(path), bytes}}
    else
      {:error, :binary}
    end
  end

  @spec translate_text_file_error(term()) :: text_file_refusal()
  defp translate_text_file_error({:file_too_large, _path, actual, limit}),
    do: {:too_large, actual, limit}

  defp translate_text_file_error({:non_regular_file, _path, :directory}), do: :directory

  defp translate_text_file_error({:non_regular_file, _path, :symlink}),
    do: {:unreadable, "symbolic links cannot be attached"}

  defp translate_text_file_error({:non_regular_file, _path, type}),
    do: {:unreadable, "only regular files can be attached (#{type})"}

  defp translate_text_file_error({:file_changed_during_read, _path}),
    do: {:unreadable, "the file changed while it was being read"}

  defp translate_text_file_error({:file_read_failed, _path, :enoent}), do: :not_found
  defp translate_text_file_error({:file_read_failed, _path, :enotdir}), do: :not_found
  defp translate_text_file_error({:file_read_failed, _path, :eisdir}), do: :directory

  defp translate_text_file_error({:file_read_failed, _path, reason}),
    do: {:unreadable, format_posix_reason(reason)}

  @doc "Short reason clause explaining why a text file cannot be attached as a snapshot."
  @spec text_file_refusal_reason(text_file_refusal()) :: String.t()
  def text_file_refusal_reason(:not_found), do: "the file could not be found"
  def text_file_refusal_reason(:directory), do: "directories cannot be attached"
  def text_file_refusal_reason(:empty), do: "it is empty"

  def text_file_refusal_reason(:binary),
    do: "only PNG, JPEG, GIF or WebP images and UTF-8 text files can be attached"

  def text_file_refusal_reason({:too_large, actual, limit}),
    do:
      "it is #{format_text_size(actual)}, the limit for text snapshots is #{format_text_size(limit)}"

  def text_file_refusal_reason({:unreadable, reason}), do: reason

  @doc "Formats a user-facing refusal message for a rejected text file."
  @spec text_file_refusal_message(String.t(), text_file_refusal()) :: String.t()
  def text_file_refusal_message(name, {:too_large, actual, limit}),
    do:
      "Not attached: #{name} is #{format_text_size(actual)}, the limit for text snapshots is #{format_text_size(limit)}"

  def text_file_refusal_message(name, reason),
    do: "Not attached: #{name}, because #{text_file_refusal_reason(reason)}"

  @spec format_posix_reason(atom()) :: String.t()
  defp format_posix_reason(:eacces), do: "permission denied"
  defp format_posix_reason(reason), do: "it could not be read (#{reason})"

  @spec format_text_size(non_neg_integer()) :: String.t()
  defp format_text_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_text_size(bytes) when bytes < 1_048_576, do: "#{ceil(bytes / 1024)} KiB"

  defp format_text_size(bytes),
    do: :erlang.float_to_binary(bytes / 1_048_576, decimals: 1) <> " MB"

  @doc "Labels how a retained text snapshot was captured."
  @spec snapshot_label(DraftSnapshot.source_kind()) :: String.t()
  def snapshot_label(:selection), do: "Selection snapshot"
  def snapshot_label(:buffer), do: "Buffer snapshot"
  def snapshot_label(:file), do: "File snapshot"
  def snapshot_label(:diagnostics), do: "Diagnostics snapshot"

  @doc "Returns the stable retained identity and captured revision of a snapshot."
  @spec identity(DraftSnapshot.attachment()) :: identity() | nil
  def identity({_kind, _source, _label, revision, {:snapshot, %Reference{token: token}}}),
    do: {token, revision}

  def identity(_attachment), do: nil

  @doc "Adds captured text verbatim after the prompt and checks the selected route's advertised input limit."
  @spec append_to_prompt(
          String.t() | [ContentPart.t()],
          [{DraftSnapshot.attachment(), String.t()}],
          ModelSelection.t() | nil
        ) ::
          {:ok, [ContentPart.t()]}
          | {:error, :attachment_route_unsupported | :draft_attachments_too_large}
  def append_to_prompt(prompt, snapshots, %ModelSelection{policy: %{limits: limits}, route: route}) do
    case route.metadata do
      %{modalities: %{input: inputs}} when is_list(inputs) ->
        if :text in inputs,
          do: append_text_parts(prompt, snapshots, limits),
          else: {:error, :attachment_route_unsupported}

      _not_advertised ->
        append_text_parts(prompt, snapshots, limits)
    end
  end

  def append_to_prompt(_prompt, _snapshots, _selection),
    do: {:error, :attachment_route_unsupported}

  @spec append_text_parts(
          String.t() | [ContentPart.t()],
          [{DraftSnapshot.attachment(), String.t()}],
          Limits.t()
        ) ::
          {:ok, [ContentPart.t()]} | {:error, :draft_attachments_too_large}
  defp append_text_parts(prompt, snapshots, %Limits{
         input: input,
         context: context,
         request_output: output
       }) do
    parts = if is_binary(prompt), do: [ContentPart.text(prompt)], else: prompt

    parts =
      parts ++
        Enum.map(snapshots, fn {{kind, _source, label, _revision, _capture}, text} ->
          ContentPart.text(
            IO.iodata_to_binary(["\n\n", snapshot_label(kind), ": ", label, "\n", text])
          )
        end)

    estimated = Enum.reduce(parts, 0, &estimate_text_part/2)

    if (is_integer(input) and estimated > input) or
         (is_integer(context) and estimated + output > context),
       do: {:error, :draft_attachments_too_large},
       else: {:ok, parts}
  end

  @spec estimate_text_part(ContentPart.t(), non_neg_integer()) :: non_neg_integer()
  defp estimate_text_part(%ContentPart{type: :text, text: text}, total),
    do: total + TokenEstimator.estimate_string(text)

  defp estimate_text_part(_other, total), do: total

  @doc "Stages exact text with a delivery pin. The record writer transfers or releases this pin."
  @spec capture_text(GenServer.server(), text_snapshot()) ::
          {:ok, DraftSnapshot.attachment(), {:delivery, String.t(), String.t()}}
          | {:error, term()}
  def capture_text(store, {kind, source, label, text})
      when kind in [:selection, :buffer, :file, :diagnostics] and is_binary(source) and
             is_binary(label) and
             is_binary(text) and byte_size(text) in 1..@max_bytes do
    with true <- String.valid?(text) || {:error, :invalid_attachment_text},
         {:ok, reference, key} <- capture_bytes(store, text, @media_type) do
      {:ok, {kind, source, label, reference.sha256, {:snapshot, reference}}, key}
    end
  end

  def capture_text(_store, _snapshot), do: {:error, :invalid_attachment_text}

  @doc """
  Stores exact bytes for a composer draft with a delivery pin, which the record writer transfers or releases.

  Text snapshots and composer images both store their copies through this, so a stalled or failed write is settled the same way for both.
  """
  @spec capture_bytes(GenServer.server(), binary(), String.t()) ::
          {:ok, Reference.t(), {:delivery, String.t(), String.t()}} | {:error, term()}
  def capture_bytes(store, bytes, media_type)
      when is_binary(bytes) and byte_size(bytes) > 0 and is_binary(media_type) do
    key =
      {:delivery, "composer-attachment",
       Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)}

    with {:ok, spec} <-
           CaptureSpec.new(
             delivery_key: key,
             owner_pid: self(),
             media_type: media_type,
             mode: :bytes,
             expected_bytes: byte_size(bytes)
           ),
         {:ok, capture} <- ArtifactStore.begin(store, spec),
         {:ok, reference} <- write_capture(store, capture, bytes, key) do
      {:ok, reference, key}
    end
  end

  @doc "Reads only complete, matching bytes from this record. It never reopens the source."
  @spec read_text(GenServer.server(), DraftSnapshot.attachment()) ::
          {:ok, String.t()} | {:error, term()}
  def read_text(store, {_kind, _source, _label, revision, {:snapshot, reference}})
      when is_struct(reference, Reference) do
    case reference do
      %Reference{bytes: bytes, media_type: @media_type, sha256: ^revision}
      when bytes in 1..@max_bytes ->
        with {:ok, range} <- Range.new(:full, :bytes, 0, bytes, bytes),
             {:ok, %Fetched{capture: :complete, reference: ^reference, bytes: text}} <-
               ArtifactStore.fetch(store, reference, range),
             true <- String.valid?(text) do
          {:ok, text}
        else
          {:error, _reason} = error -> error
          _invalid -> {:error, :invalid_attachment_snapshot}
        end

      _invalid ->
        {:error, :invalid_attachment_snapshot}
    end
  end

  def read_text(_store, _attachment), do: {:error, :unsupported_attachment}

  @doc "Reads the complete stored bytes a reference names, checking their size and hash."
  @spec read_bytes(GenServer.server(), Reference.t()) :: {:ok, binary()} | {:error, term()}
  def read_bytes(store, %Reference{bytes: bytes, sha256: sha256} = reference) when bytes > 0 do
    with {:ok, range} <- Range.new(:full, :bytes, 0, bytes, bytes),
         {:ok, %Fetched{capture: :complete, reference: ^reference, bytes: data}} <-
           ArtifactStore.fetch(store, reference, range),
         ^sha256 <- Reference.digest(data) do
      {:ok, data}
    else
      {:error, _reason} = error -> error
      _invalid -> {:error, :invalid_attachment_snapshot}
    end
  end

  def read_bytes(_store, _reference), do: {:error, :invalid_attachment_snapshot}

  @definitive_missing_reasons [
    :artifact_corrupt,
    :unknown_reference,
    :unauthorized,
    :invalid_reference,
    :reference_mismatch
  ]

  @doc """
  Checks whether the artifact metadata and stored bytes referenced by `reference` are still readable.

  Distinguishes definitive loss (`:missing`) from transient store failures (`{:error, reason}`) so callers never permanently unpin healthy artifacts during a timeout or crash.
  """
  @spec availability(GenServer.server(), Reference.t()) ::
          :available | :missing | {:error, term()}
  def availability(store, %Reference{bytes: 0, token: token}) when is_binary(token) do
    classify_availability(ArtifactStore.reference(store, token))
  catch
    :exit, reason -> {:error, reason}
  end

  def availability(store, %Reference{bytes: bytes} = reference) when bytes > 0 do
    case Range.new(:requested, :bytes, 0, 1, bytes) do
      {:ok, range} -> classify_availability(ArtifactStore.fetch(store, reference, range))
      {:error, _reason} -> :missing
    end
  catch
    :exit, reason -> {:error, reason}
  end

  def availability(_store, _reference), do: :missing

  @spec classify_availability({:ok, term()} | {:error, term()}) ::
          :available | :missing | {:error, term()}
  defp classify_availability({:ok, _result}), do: :available

  defp classify_availability({:error, reason}) when reason in @definitive_missing_reasons,
    do: :missing

  defp classify_availability({:error, reason}), do: {:error, reason}

  @doc "Returns true when the artifact metadata and stored bytes referenced by `reference` are still readable."
  @spec available?(GenServer.server(), Reference.t()) :: boolean()
  def available?(store, reference), do: availability(store, reference) == :available

  @spec write_capture(GenServer.server(), Capture.t(), binary(), tuple()) ::
          {:ok, Reference.t()} | {:error, term()}
  defp write_capture(store, capture, bytes, key) do
    with :ok <- append_bytes(store, capture, bytes, 0),
         {:ok, %Stored{capture: :complete, reference: reference}} <-
           ArtifactStore.finish(store, capture, :complete) do
      {:ok, reference}
    else
      {:ok, %Stored{capture: {:incomplete, reason}}} ->
        _release = ArtifactStore.release(store, key)
        {:error, reason}

      {:error, :storage_timeout} = abandoned ->
        :ok = settle_abandoned(store, capture, key)
        abandoned

      {:error, _reason} = error ->
        _cancel = ArtifactStore.cancel(store, capture)
        error
    end
  end

  @spec append_bytes(GenServer.server(), Capture.t(), binary(), non_neg_integer()) ::
          :ok | {:error, term()}
  defp append_bytes(_store, _capture, bytes, offset) when offset == byte_size(bytes), do: :ok

  defp append_bytes(store, capture, bytes, offset) do
    count = min(@append_bytes, byte_size(bytes) - offset)
    chunk = binary_part(bytes, offset, count)

    case ArtifactStore.append(store, capture, chunk) do
      {:ok, _progress} -> append_bytes(store, capture, bytes, offset + count)
      {:error, _reason} = error -> error
    end
  end

  # Only this function knows the random composer delivery key, so no later
  # lookup can adopt a capture whose finish committed after the caller gave up.
  # The cancel queues behind the stalled request. If the capture already became
  # terminal, or the store is still stalled, the queued release removes the
  # delivery pin once the late finish commits, leaving the artifact unpinned.
  @spec settle_abandoned(GenServer.server(), Capture.t(), tuple()) :: :ok
  defp settle_abandoned(store, %Capture{call_timeout: timeout} = capture, key) do
    case ArtifactStore.cancel(store, capture) do
      {:error, reason} when reason in [:capture_not_open, :storage_timeout] ->
        _release = ArtifactStore.release(store, key, timeout)
        :ok

      _canceled_or_unknown ->
        :ok
    end
  end
end
