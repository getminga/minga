defmodule Minga.Platform.System do
  @moduledoc """
  Production backend for OS-level desktop operations.

  - **macOS:** Uses AppleScriptObjC to call Foundation's native Trash API.
  - **Linux:** Uses `gio trash` (GNOME/freedesktop) which follows the
    freedesktop Trash spec (`~/.local/share/Trash/`).
  """

  @spec trash(String.t()) :: :ok | {:error, String.t()}
  def trash(path) do
    case :os.type() do
      {:unix, :darwin} -> trash_macos(path)
      {:unix, _} -> trash_linux(path)
      {:win32, _} -> {:error, "Windows trash not supported"}
    end
  end

  @doc """
  Applies POSIX permission `mode` (preserving `0o7777` bits).

  Erlang's `File.chmod/2` strips the sticky bit (`0o1000`) on some OTP builds,
  so when `0o1000` is requested and stripped by `File.chmod/2`, this falls back
  to `chmod -- <octal> <path>` for non-symlinks. Callers inside `MingaEditor`
  should invoke this only from supervised tasks, never on the editor GenServer.
  """
  @spec chmod_preserving_special(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  def chmod_preserving_special(path, mode) when is_binary(path) and is_integer(mode) do
    target_mode = Bitwise.band(mode, 0o7777)

    with :ok <- File.chmod(path, target_mode),
         {:ok, %File.Stat{mode: actual_mode}} <- File.lstat(path) do
      if Bitwise.band(actual_mode, 0o7777) == target_mode or
           Bitwise.band(target_mode, 0o1000) == 0 do
        :ok
      else
        chmod_with_sticky_fallback(path, target_mode)
      end
    end
  end

  @spec chmod_with_sticky_fallback(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  defp chmod_with_sticky_fallback(path, target_mode) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} ->
        {:error, :unexpected_entry_type}

      {:ok, _stat} ->
        octal = target_mode |> Integer.to_string(8) |> String.pad_leading(4, "0")

        case System.cmd("chmod", ["--", octal, path], stderr_to_stdout: true) do
          {_out, 0} -> :ok
          {out, code} -> {:error, {:chmod_failed, code, String.trim(out)}}
        end

      {:error, _reason} = error ->
        error
    end
  rescue
    ErlangError -> {:error, :chmod_unavailable}
  end

  @spec open_url(String.t()) :: :ok | {:error, String.t()}
  def open_url(url) do
    case :os.type() do
      {:unix, :darwin} -> launch_url("open", ["--", url])
      {:unix, _os} -> launch_url("xdg-open", [url])
      _os -> {:error, "Opening links is not supported on this platform"}
    end
  end

  @spec open_file(String.t()) :: :ok | {:error, String.t()}
  def open_file(path) do
    case :os.type() do
      {:unix, :darwin} -> launch_url("open", ["--", path])
      {:unix, _os} -> launch_url("xdg-open", [path])
      _os -> {:error, "Opening files is not supported on this platform"}
    end
  end

  @spec launch_url(String.t(), [String.t()]) :: :ok | {:error, String.t()}
  defp launch_url(executable, args) do
    case System.cmd(executable, args, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {_, status} -> {:error, "#{executable} exited with status #{status}"}
    end
  rescue
    ErlangError -> {:error, "#{executable} could not start"}
  end

  @spec trash_macos(String.t()) :: :ok | {:error, String.t()}
  defp trash_macos(path), do: Minga.Platform.MacOSTrash.trash(path)

  @spec trash_linux(String.t()) :: :ok | {:error, String.t()}
  defp trash_linux(path) do
    case System.cmd("gio", ["trash", path], stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {output, _} ->
        # gio not available, try trash-cli as fallback
        case System.cmd("trash-put", [path], stderr_to_stdout: true) do
          {_, 0} -> :ok
          _ -> {:error, "gio trash failed: #{String.trim(output)}"}
        end
    end
  rescue
    e in ErlangError -> {:error, "trash command not found: #{inspect(e)}"}
  end
end
