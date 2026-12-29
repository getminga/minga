defmodule Minga.Buffer.RemoteIO do
  @moduledoc """
  Runs a remote file transaction from immutable bytes and baseline metadata.
  The Buffer alone owns the pending request and installs the result. No worker
  receives the document, undo history, or permission to update the Buffer.
  """
  alias Minga.Buffer.{Persistence, SaveIntent, SaveState, State, TextSnapshot}
  alias Minga.Distribution.{ConnectionManager, Work}

  @type action ::
          :save
          | :auto
          | :force_save
          | SaveIntent.t()
          | :reload
          | {:reload, binary()}
          | {:prepare, String.t(), boolean()}
          | {:open, String.t()}
          | :external
          | :acknowledge
          | :conflict
  @type caller ::
          GenServer.from()
          | {:editor, reference()}
          | :auto
          | {:reject, GenServer.from() | {:editor, reference()}, map()}
  @type pending :: %{
          ref: reference(),
          from: caller(),
          target: Work.target(),
          snapshot: TextSnapshot.identity(),
          path: String.t(),
          action: action(),
          write?: boolean(),
          resume_auto_save?: boolean(),
          content: binary() | nil
        }

  @spec start(State.t(), TextSnapshot.identity(), caller(), action()) ::
          {:ok, pending()} | {:error, term()}
  def start(%{storage: {:remote, peer, _} = storage} = state, snapshot, from, action) do
    target = target(state.remote_destination || peer, action)
    path = path(action, state.file_path)
    write? = action in [:save, :auto, :force_save] or is_struct(action, SaveIntent)
    content = if write?, do: Minga.Buffer.Document.content(state.document)
    owner = self()
    baseline = state.save_state

    operation = fn ->
      Minga.Telemetry.span([:minga, :remote, :file], %{buffer: owner, write?: write?}, fn ->
        execute(action, storage, target, path, owner, snapshot, baseline, content)
      end)
    end

    with {:ok, ref} <-
           Work.start(target, :buffer_io, operation,
             key: {:file, Path.expand(path)},
             timeout: 26_000
           ) do
      {:ok,
       %{
         ref: ref,
         from: from,
         target: target,
         snapshot: snapshot,
         path: path,
         write?: write?,
         resume_auto_save?: false,
         action: action,
         content: content
       }}
    end
  end

  @doc "Returns the live dial for fresh manual work, never a replacement consent."
  @spec manual_attempt(ConnectionManager.destination()) :: ConnectionManager.destination() | nil
  def manual_attempt(row) do
    current = ConnectionManager.connected(row.name, row.owner)
    if current && ConnectionManager.same_consent?(row, current), do: current
  end

  # Pending writes and offered reviews always keep their original attempt.
  defp target(%{} = row, action)
       when action in [:save, :force_save, :reload] or is_struct(action, SaveIntent) or
              (is_tuple(action) and elem(action, 0) == :prepare) do
    manual_attempt(row) || row
  end

  defp target(row, _action), do: row

  defp path(%SaveIntent{target: target}, _), do: target
  defp path({:open, path}, _), do: path
  defp path({:prepare, path, _}, _), do: Path.expand(path)
  defp path(_, current), do: current

  defp execute({:prepare, _, overwrite}, storage, _, path, owner, {origin, _, _}, _, _) do
    cond do
      Persistence.same_file?(storage, origin, path) ->
        {:ok, SaveIntent.current_file(path, origin, overwrite, owner)}

      overwrite ->
        {:ok, SaveIntent.overwrite(path, owner, origin)}

      true ->
        case Persistence.file_info(storage, path) do
          {:ok, _} -> {:error, :file_exists}
          {:error, :enoent} -> {:ok, SaveIntent.absent(path, owner, origin)}
          error -> error
        end
    end
  end

  defp execute(:conflict, storage, _, path, _, _, _, _),
    do: Persistence.read_content(storage, path)

  defp execute(action, storage, _, path, _, _, _, nil) do
    with {:ok, bytes} <- Persistence.read_content(storage, path),
         {:ok, metadata} <- metadata(storage, path) do
      case action do
        {:reload, offered} when offered != bytes -> {:error, :stale}
        _ -> {:read, bytes, metadata}
      end
    end
  end

  defp execute(
         action,
         {:remote, peer, _} = storage,
         target,
         path,
         _,
         {origin, _, _},
         baseline,
         content
       ) do
    with {:ok, policy} <- policy(action, storage, origin, path, baseline),
         :ok <- authorize(target) do
      write(peer, storage, path, content, policy)
    else
      {:error, reason} -> {:not_written, reason}
    end
  end

  defp write(peer, storage, path, content, policy) do
    case Persistence.write_remote(peer, path, content, policy) do
      :ok ->
        with {:ok, metadata} <- metadata(storage, path), do: {:written, metadata}

      # Only errors proving that the target could not be opened are safe.
      # The same error from the post-write stat is an uncertain write.
      {:error, :eexist} ->
        {:not_written, :file_exists}

      {:error, reason} when reason in [:enoent, :enotdir, :eisdir] ->
        {:not_written, reason}

      error ->
        error
    end
  end

  defp authorize(target) do
    if Work.authorized?(target), do: :ok, else: {:error, :disconnected}
  end

  defp policy(
         %SaveIntent{expectation: :current_file, overwrite: overwrite},
         storage,
         origin,
         path,
         baseline
       ) do
    if Persistence.same_file?(storage, origin, path),
      do: policy(if(overwrite, do: :force_save, else: :save), storage, origin, path, baseline),
      else: {:error, :stale}
  end

  defp policy(%SaveIntent{expectation: :absent}, _, _, _, _), do: {:ok, :exclusive_create}
  defp policy(%SaveIntent{expectation: :any}, _, _, _, _), do: {:ok, :replace}
  defp policy(:force_save, _, _, _, _), do: {:ok, :replace}

  defp policy(action, storage, _, path, baseline) do
    hash = SaveState.file_hash(baseline)

    case Persistence.read_content(storage, path) do
      {:ok, bytes} ->
        if Persistence.content_fingerprint(bytes) == hash,
          do: {:ok, :replace},
          else: {:error, :file_changed}

      {:error, :enoent} when is_nil(hash) ->
        {:ok, :exclusive_create}

      {:error, :enoent} when action == :auto ->
        {:error, :deleted}

      {:error, :enoent} ->
        {:error, :file_changed}

      error ->
        error
    end
  end

  defp metadata(storage, path) do
    with {:ok, %{mtime: mtime, size: size}} <- Persistence.file_info(storage, path),
         do: {:ok, {mtime, size}}
  end
end
