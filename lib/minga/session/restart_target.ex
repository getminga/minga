defmodule Minga.Session.RestartTarget do
  @moduledoc """
  One-shot handoff of the active project root across an intentional restart (`SPC q r` / `:restart`).

  Each interactive launcher assigns a stable instance ID across its restart loop
  (`MINGA_APP_INSTANCE_ID` on macOS bundle mode, `MINGA_RESTART_INSTANCE_ID` on shell launchers).
  When the editor exits with status `75`, it atomically writes the active project root (or `nil`
  when restarting from projectless Home) to `restart-<id>.json` inside the session directory.
  The fresh BEAM reads and deletes that file once in `Minga.CLI.prepare_startup/2`, so concurrent
  instances never collide and normal cold launches never inherit a stale target.
  """

  @version 1
  @default_instance_id "default"

  @typedoc "Result of consuming a one-shot restart target."
  @type take_result :: {:ok, String.t() | nil} | :none

  @doc "Returns the path of the one-shot restart target file for the current launcher instance."
  @spec path(keyword()) :: String.t()
  def path(opts \\ []) do
    dir = Keyword.get_lazy(opts, :session_dir, &default_session_dir/0)
    id = opts |> resolve_instance_id() |> sanitize_instance_id()
    Path.join(dir, "restart-#{id}.json")
  end

  @doc "Atomically writes the active project root (or `nil`) for the next restart boot."
  @spec write(String.t() | nil, keyword()) :: :ok | {:error, term()}
  def write(project_root, opts \\ []) when is_binary(project_root) or is_nil(project_root) do
    target = path(opts)
    dir = Path.dirname(target)
    tmp = "#{target}.#{System.unique_integer([:positive])}.tmp"
    payload = JSON.encode!(%{"version" => @version, "project_root" => project_root})

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, payload),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, target) do
      :ok
    else
      error ->
        File.rm(tmp)
        error
    end
  end

  @doc """
  Reads and unconditionally deletes the one-shot restart target for this launcher instance.

  Returns `{:ok, root}` when the file records an existing directory, `{:ok, nil}` when the user
  restarted from projectless Home, or `:none` when no valid target file exists.
  """
  @spec take(keyword()) :: take_result()
  def take(opts \\ []) do
    target = path(opts)

    case File.read(target) do
      {:ok, contents} ->
        File.rm(target)
        decode_target(contents)

      {:error, _reason} ->
        :none
    end
  end

  @spec decode_target(binary()) :: take_result()
  defp decode_target(contents) do
    case JSON.decode(contents) do
      {:ok, %{"version" => @version, "project_root" => nil}} ->
        {:ok, nil}

      {:ok, %{"version" => @version, "project_root" => root}}
      when is_binary(root) and root != "" ->
        if File.dir?(root), do: {:ok, root}, else: :none

      _invalid ->
        :none
    end
  end

  @spec resolve_instance_id(keyword()) :: String.t()
  defp resolve_instance_id(opts) do
    raw =
      Keyword.get(opts, :instance_id) ||
        non_empty_env("MINGA_APP_INSTANCE_ID") ||
        non_empty_env("MINGA_RESTART_INSTANCE_ID")

    if is_binary(raw) and raw != "", do: raw, else: @default_instance_id
  end

  @spec non_empty_env(String.t()) :: String.t() | nil
  defp non_empty_env(name) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" -> value
      _other -> nil
    end
  end

  @spec sanitize_instance_id(String.t()) :: String.t()
  defp sanitize_instance_id(id) do
    case String.replace(id, ~r/[^A-Za-z0-9._-]/, "_") do
      "" -> @default_instance_id
      cleaned -> cleaned
    end
  end

  @spec default_session_dir() :: String.t()
  defp default_session_dir do
    Path.join(
      System.get_env("XDG_DATA_HOME") || Path.expand("~/.local/share"),
      "minga/sessions"
    )
  end
end
