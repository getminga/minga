defmodule MingaEditor.Agent.ImageOpen do
  @moduledoc """
  Opens a composer image in the system's default image app.

  The app is given the draft's stored copy, never the file the image was attached from, so an image opens after its original is moved or deleted. The copy is written as a read-only file named `<sha256>.<ext>` under Minga's cache directory, so opening the same image twice reuses one file and an edit in the image app cannot change what is sent.

  These files are disposable. The draft's files are deleted when it is sent or cleared (`discard/1`), and the whole directory when the editor starts (`clear/0`).

  `open/2` reads the store and writes and launches the file, so it runs in a worker, never on the Editor.
  """

  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftImages

  @extensions %{
    "image/png" => ".png",
    "image/jpeg" => ".jpg",
    "image/gif" => ".gif",
    "image/webp" => ".webp"
  }

  @doc "Returns the directory the opened copies are written to."
  @spec dir() :: String.t()
  def dir do
    Application.get_env(:minga, :draft_image_open_dir) ||
      Path.join(Minga.UserPaths.cache_dir(), "draft-images")
  end

  @typedoc "A stored image descriptor openable in the default image app."
  @type openable :: %{
          required(:sha256) => String.t(),
          required(:media_type) => String.t(),
          required(:reference) => MingaAgent.Tool.Output.Reference.t(),
          optional(atom()) => term()
        }

  @doc "Returns the file an image's stored copy is written to."
  @spec path(openable()) :: String.t()
  def path(%{sha256: sha256, media_type: media_type}),
    do: Path.join(dir(), sha256 <> Map.get(@extensions, media_type, ""))

  @doc """
  Writes the image's stored copy from the session's artifact store and opens it in the default app.

  Answers why when it cannot, in words that finish the sentence "Can't open Image 2: …".
  """
  @spec open(
          GenServer.server(),
          openable(),
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
        ) :: :ok | {:error, String.t()}
  def open(session, %{sha256: _, media_type: _, reference: _} = image, driver \\ nil) do
    with {:ok, bytes} <- stored_bytes(session, image, driver),
         {:ok, path} <- write(image, bytes) do
      Minga.Platform.open_file(path)
    end
  end

  @doc "Formats a brokered remote image read failure to finish \"Can't open Image N: ...\"."
  @spec remote_read_error(term()) :: String.t()
  def remote_read_error(:unsupported),
    do: "the remote server needs an upgrade to open images"

  def remote_read_error(reason) when reason in [:timeout, {:remote_unavailable, :timeout}],
    do: "reading the image from the remote server timed out"

  def remote_read_error({:session_unavailable, {:timeout, _call}}),
    do: "reading the image from the remote server timed out"

  def remote_read_error({:remote_unavailable, _reason}),
    do: "the remote server is unreachable"

  def remote_read_error(reason) when reason in [:destination_changed, :not_driver],
    do: "the remote conversation is disconnected"

  def remote_read_error(reason) when reason in [:not_found, :stale_target],
    do: "its conversation is not running"

  def remote_read_error(:unauthorized),
    do: "access to the remote conversation was denied"

  def remote_read_error(_reason),
    do: "its stored copy could not be read"

  @spec stored_bytes(
          GenServer.server(),
          openable(),
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
        ) :: {:ok, binary()} | {:error, String.t()}
  defp stored_bytes(session, image, driver) when is_pid(session) and node(session) != node() do
    case MingaEditor.Remote.SessionClient.read_image_bytes(session, image.reference, driver) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, remote_read_error(reason)}
    end
  catch
    :exit, _reason -> {:error, remote_read_error({:remote_unavailable, :noconnection})}
  end

  defp stored_bytes(session, image, _driver) do
    # minga:allow-blocking — `open/3` runs in a worker the Editor starts, never on the Editor itself.
    with {:ok, store} <- MingaAgent.Session.artifact_store(session),
         {:ok, bytes} <- DraftAttachment.read_bytes(store, image.reference) do
      {:ok, bytes}
    else
      {:error, _reason} -> {:error, "its stored copy could not be read"}
    end
  catch
    :exit, _reason -> {:error, "its conversation is not running"}
  end

  # The name is the content's hash, so a file already there with the right size is the same image.
  @spec write(openable(), binary()) :: {:ok, String.t()} | {:error, String.t()}
  defp write(image, bytes) do
    path = path(image)

    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} when size == byte_size(bytes) -> {:ok, path}
      _missing_or_different -> write_read_only(path, bytes)
    end
  end

  @spec write_read_only(String.t(), binary()) :: {:ok, String.t()} | {:error, String.t()}
  defp write_read_only(path, bytes) do
    temporary = path <> ".#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(temporary, bytes),
         :ok <- File.chmod(temporary, 0o444),
         :ok <- File.rename(temporary, path) do
      {:ok, path}
    else
      {:error, reason} ->
        _ = File.rm(temporary)

        {:error,
         "a copy could not be written to #{Path.dirname(path)} (#{:file.format_error(reason)})"}
    end
  end

  @doc """
  Deletes the opened copies of a draft's images, as its send or clear does. Copies never opened are skipped.

  The send runs on the Editor, so the files go in a task when the editor's task supervisor is running. The deletion is the `[:minga, :agent, :draft_images_discard]` telemetry span, with the deleted `paths` in its metadata, so its `:stop` event marks the moment the copies are gone.
  """
  @spec discard(DraftImages.t()) :: :ok
  def discard(%DraftImages{} = images) do
    if not DraftImages.empty?(images) do
      paths = images.images |> Map.values() |> Enum.map(&path/1)

      delete = fn -> delete_copies(paths) end

      case Process.whereis(Minga.Eval.TaskSupervisor) do
        nil -> delete.()
        supervisor -> {:ok, _worker} = Task.Supervisor.start_child(supervisor, delete)
      end
    end

    :ok
  end

  @spec delete_copies([String.t()]) :: :ok
  defp delete_copies(paths) do
    Minga.Telemetry.span([:minga, :agent, :draft_images_discard], %{paths: paths}, fn ->
      Enum.each(paths, &File.rm/1)
    end)
  end

  @doc "Deletes every opened copy, as the editor does when it starts."
  @spec clear() :: :ok
  def clear do
    _ = File.rm_rf(dir())
    :ok
  end
end
