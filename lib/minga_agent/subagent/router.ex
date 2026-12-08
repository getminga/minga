defmodule MingaAgent.Subagent.Router do
  @moduledoc """
  Selects local or remote execution for subagent tasks using worker capability metadata.

  Under `:auto`, isolated worktree tasks that do not require macOS route to an
  online, non-draining Linux worker advertising a matching repository. Tasks
  requiring `:macos`, explicit `:local` targets, `worktree: false` edits, tasks
  referencing uncommitted local editor buffers, or tasks with no matching online
  worker stay on the local host.
  """

  alias Minga.Buffer
  alias Minga.Distribution.ConnectionManager
  alias Minga.Distribution.WorkerCapabilities

  @typedoc "Caller host selection for a subagent task."
  @type host_target :: :auto | :local | {:remote, String.t()}

  @typedoc "Caller platform constraint for a subagent task."
  @type platform_target :: :any | :linux | :macos

  @typedoc "Resolved remote execution target."
  @type remote_target :: %{
          server_name: String.t(),
          node: node(),
          capabilities: WorkerCapabilities.t() | nil,
          matched_repo_path: String.t() | nil,
          worktree?: boolean()
        }

  @typedoc "Result of resolving where a subagent task should run."
  @type decision :: {:ok, :local | {:remote, remote_target()}} | {:error, String.t()}

  @doc ~S[Parses a raw host argument (`nil`, `"auto"`, `"local"`, or server name).]
  @spec parse_host(term()) :: {:ok, host_target()} | {:error, String.t()}
  def parse_host(nil), do: {:ok, :auto}
  def parse_host(:auto), do: {:ok, :auto}
  def parse_host(:local), do: {:ok, :local}
  def parse_host({:remote, name}) when is_binary(name) and name != "", do: {:ok, {:remote, name}}

  def parse_host(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, "host must not be empty."}
      "auto" -> {:ok, :auto}
      "local" -> {:ok, :local}
      server_name -> {:ok, {:remote, server_name}}
    end
  end

  def parse_host(other),
    do: {:error, ~s(host must be "auto", "local", or a server name; got #{inspect(other)}.)}

  @doc ~S[Parses a raw platform constraint (`nil`, `"any"`, `"linux"`, `"macos"`).]
  @spec parse_platform(term()) :: {:ok, platform_target()} | {:error, String.t()}
  def parse_platform(nil), do: {:ok, :any}
  def parse_platform(platform) when platform in [:any, :linux, :macos], do: {:ok, platform}
  def parse_platform("any"), do: {:ok, :any}
  def parse_platform("linux"), do: {:ok, :linux}
  def parse_platform("macos"), do: {:ok, :macos}

  def parse_platform(other),
    do: {:error, ~s(platform must be "any", "linux", or "macos"; got #{inspect(other)}.)}

  @doc """
  Resolves where a subagent task should execute given host/platform/worktree preferences and live workers.
  """
  @spec resolve(keyword()) :: decision()
  def resolve(opts) when is_list(opts) do
    host = Keyword.get(opts, :host, :auto)
    platform = Keyword.get(opts, :platform, :any)
    worktree = Keyword.get(opts, :worktree)
    project_root = Keyword.get(opts, :project_root)
    toolchains = Keyword.get(opts, :toolchains, [])
    current_os = Keyword.get_lazy(opts, :current_os, &WorkerCapabilities.current_os/0)
    repo_info_fun = Keyword.get(opts, :repo_info_fun, &WorkerCapabilities.repo_info/1)
    dirty_files_fun = Keyword.get(opts, :dirty_files_fun, &default_dirty_files/1)
    workers_fun = Keyword.get(opts, :workers_fun, &ConnectionManager.available_workers/1)

    all_workers_fun =
      Keyword.get(opts, :all_workers_fun, &ConnectionManager.all_worker_capabilities/0)

    repo_info = if is_binary(project_root), do: repo_info_fun.(project_root), else: nil

    case host do
      :local ->
        resolve_local(platform, current_os)

      {:remote, server_name} ->
        resolve_named_remote(
          server_name,
          platform,
          worktree,
          toolchains,
          repo_info,
          workers_fun,
          all_workers_fun
        )

      :auto ->
        resolve_auto(
          platform,
          worktree,
          project_root,
          toolchains,
          repo_info,
          dirty_files_fun,
          workers_fun
        )
    end
  end

  @doc """
  Returns concise environment lines describing connected remote workers, or `[]` when none are connected.
  """
  @spec environment_lines((-> [ConnectionManager.worker_summary()])) :: [String.t()]
  def environment_lines(all_workers_fun \\ &ConnectionManager.all_worker_capabilities/0) do
    connected =
      all_workers_fun.()
      |> Enum.filter(&(&1.status == :connected))

    case connected do
      [] ->
        []

      workers ->
        formatted = Enum.map_join(workers, "; ", &format_worker_summary/1)

        [
          "- Remote workers: #{formatted}. " <>
            "Use `task` with `host: \"auto\"` (default) to offload Linux-capable worktree tasks, `host: \"local\"` / `platform: \"macos\"` for macOS or uncommitted local buffer edits, or a worker name to target one directly."
        ]
    end
  end

  @doc "Formats one connected worker summary for prompt and introspection output."
  @spec format_worker_summary(ConnectionManager.worker_summary()) :: String.t()
  def format_worker_summary(%{server_name: name, capabilities: nil}) do
    "#{name} (connected, capabilities unavailable)"
  end

  def format_worker_summary(%{server_name: name, capabilities: caps}) do
    drain_tag = if Map.get(caps, :draining?, false), do: ", draining", else: ""
    os = Map.get(caps, :os, :unknown)
    arch = Map.get(caps, :arch, "unknown")
    cpus = Map.get(caps, :schedulers_online, "?")
    "#{name} (#{os}, #{arch}, #{cpus} CPUs#{drain_tag})"
  end

  # ── Private ────────────────────────────────────────────────────────────────

  @spec resolve_local(platform_target(), atom()) :: decision()
  defp resolve_local(:any, _current_os), do: {:ok, :local}

  defp resolve_local(platform, current_os) when platform == current_os, do: {:ok, :local}

  defp resolve_local(platform, current_os) do
    {:error,
     "Task requested local host (#{current_os}), which does not match platform #{platform}."}
  end

  @spec resolve_named_remote(
          String.t(),
          platform_target(),
          boolean() | nil,
          [atom()],
          WorkerCapabilities.repo_info() | nil,
          (keyword() -> [ConnectionManager.available_worker()]),
          (-> [ConnectionManager.worker_summary()])
        ) :: decision()
  defp resolve_named_remote(
         server_name,
         platform,
         worktree,
         toolchains,
         repo_info,
         workers_fun,
         all_workers_fun
       ) do
    req_repo = if worktree == false, do: nil, else: repo_info

    case workers_fun.(
           server_name: server_name,
           platform: platform,
           toolchains: toolchains,
           repo: req_repo
         ) do
      [worker | _] ->
        {:ok, {:remote, Map.put(worker, :worktree?, worktree != false)}}

      [] ->
        {:error,
         explain_named_worker_rejection(
           server_name,
           platform,
           toolchains,
           req_repo,
           all_workers_fun
         )}
    end
  end

  @spec explain_named_worker_rejection(
          String.t(),
          platform_target(),
          [atom()],
          WorkerCapabilities.repo_info() | nil,
          (-> [ConnectionManager.worker_summary()])
        ) :: String.t()
  defp explain_named_worker_rejection(
         server_name,
         platform,
         toolchains,
         req_repo,
         all_workers_fun
       ) do
    case Enum.find(all_workers_fun.(), &(&1.server_name == server_name)) do
      nil ->
        "Remote host #{inspect(server_name)} is not configured."

      %{status: status} when status != :connected ->
        "Remote host #{inspect(server_name)} is #{status} and cannot accept tasks."

      %{capabilities: nil} ->
        "Remote host #{inspect(server_name)} does not report worker capabilities."

      %{capabilities: %{draining?: true}} ->
        "Remote host #{inspect(server_name)} is draining and not accepting new tasks."

      %{capabilities: caps} ->
        explain_capability_mismatch(server_name, caps, platform, toolchains, req_repo)
    end
  end

  @spec explain_capability_mismatch(
          String.t(),
          WorkerCapabilities.t(),
          platform_target(),
          [atom()],
          WorkerCapabilities.repo_info() | nil
        ) :: String.t()
  defp explain_capability_mismatch(server_name, caps, platform, toolchains, req_repo) do
    cond do
      platform != :any and caps.os != platform ->
        "Remote host #{inspect(server_name)} runs #{caps.os}, not #{platform}."

      not Enum.all?(toolchains, &(&1 in Map.get(caps, :toolchains, []))) ->
        "Remote host #{inspect(server_name)} lacks required toolchains (#{inspect(toolchains)})."

      req_repo != nil and WorkerCapabilities.match_repo(caps, req_repo) == :mismatch ->
        "Remote host #{inspect(server_name)} does not have a matching checkout for #{req_repo.basename}."

      true ->
        "Remote host #{inspect(server_name)} does not satisfy the task requirements."
    end
  end

  @spec resolve_auto(
          platform_target(),
          boolean() | nil,
          String.t() | nil,
          [atom()],
          WorkerCapabilities.repo_info() | nil,
          (String.t() -> [String.t()]),
          (keyword() -> [ConnectionManager.available_worker()])
        ) :: decision()
  defp resolve_auto(
         :macos,
         _worktree,
         _project_root,
         _toolchains,
         _repo_info,
         _dirty_fn,
         _workers_fn
       ),
       do: {:ok, :local}

  defp resolve_auto(
         _platform,
         false,
         _project_root,
         _toolchains,
         _repo_info,
         _dirty_fn,
         _workers_fn
       ),
       do: {:ok, :local}

  defp resolve_auto(
         _platform,
         _worktree,
         _project_root,
         _toolchains,
         nil,
         _dirty_fn,
         _workers_fn
       ),
       do: {:ok, :local}

  defp resolve_auto(
         platform,
         worktree,
         project_root,
         toolchains,
         repo_info,
         dirty_files_fun,
         workers_fun
       ) do
    if worktree == nil and dirty_files_fun.(project_root) != [] do
      {:ok, :local}
    else
      target_platform = if platform == :any, do: :linux, else: platform

      case workers_fun.(platform: target_platform, toolchains: toolchains, repo: repo_info) do
        [worker | _] -> {:ok, {:remote, Map.put(worker, :worktree?, true)}}
        [] -> {:ok, :local}
      end
    end
  end

  @spec default_dirty_files(String.t() | nil) :: [String.t()]
  defp default_dirty_files(nil), do: []

  defp default_dirty_files(project_root) when is_binary(project_root) do
    expanded_root = Path.expand(project_root)

    Buffer.dirty_file_paths()
    |> Enum.filter(fn path ->
      expanded = Path.expand(path)
      expanded == expanded_root or String.starts_with?(expanded, expanded_root <> "/")
    end)
  end
end
