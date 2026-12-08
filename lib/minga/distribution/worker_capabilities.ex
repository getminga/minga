defmodule Minga.Distribution.WorkerCapabilities do
  @moduledoc """
  Collects and matches runtime capabilities for distributed Minga worker nodes.

  Inspects host OS, CPU architecture, scheduler count, installed toolchains,
  draining status, and advertised Git repositories without spawning external OS
  subprocesses so capability discovery stays fast and safe across nodes.
  """

  @known_toolchains [:elixir, :mix, :go, :zig, :git, :cargo, :rustc, :node, :python3, :swift]

  @typedoc "Normalized host operating system identifier."
  @type os_family :: :linux | :macos | :windows | :freebsd | atom()

  @typedoc "Advertised Git repository entry on a worker host."
  @type repo_info :: %{
          path: String.t(),
          basename: String.t(),
          remote_url: String.t() | nil
        }

  @typedoc "Capability map published by `MingaAgent.RemoteAPI.worker_capabilities/0`."
  @type t :: %{
          node: node(),
          os: os_family(),
          arch: String.t(),
          schedulers_online: pos_integer(),
          toolchains: [atom()],
          repo_roots: [String.t()],
          repos: [repo_info()],
          draining?: boolean()
        }

  @typedoc "Selection requirements checked against worker capabilities."
  @type requirement :: %{
          optional(:platform) => :any | :linux | :macos | atom(),
          optional(:toolchains) => [atom()],
          optional(:repo) => repo_info() | String.t() | nil
        }

  @doc "Collects capability metadata for the current BEAM node."
  @spec collect(keyword()) :: t()
  def collect(opts \\ []) when is_list(opts) do
    repo_roots =
      opts
      |> Keyword.get(:repo_roots, [])
      |> Enum.map(&expand_root/1)
      |> Enum.uniq()

    repos = discover_repos(repo_roots)

    %{
      node: Keyword.get(opts, :node, Node.self()),
      os: Keyword.get(opts, :os, current_os()),
      arch: Keyword.get(opts, :arch, current_arch()),
      schedulers_online: Keyword.get(opts, :schedulers_online, System.schedulers_online()),
      toolchains: Keyword.get_lazy(opts, :toolchains, &detect_toolchains/0),
      repo_roots: repo_roots,
      repos: repos,
      draining?: Keyword.get(opts, :draining?, false)
    }
  end

  @doc "Returns the normalized host OS family from `:os.type/0`."
  @spec current_os() :: os_family()
  def current_os do
    case :os.type() do
      {:unix, :darwin} -> :macos
      {:unix, :linux} -> :linux
      {:unix, :freebsd} -> :freebsd
      {:unix, name} -> name
      {:win32, _name} -> :windows
    end
  end

  @doc "Returns the normalized CPU architecture string for the current BEAM runtime."
  @spec current_arch() :: String.t()
  def current_arch do
    :erlang.system_info(:system_architecture)
    |> List.to_string()
    |> String.split("-", parts: 2)
    |> List.first()
    |> normalize_arch()
  end

  @doc "Detects known developer toolchains present on `PATH`."
  @spec detect_toolchains() :: [atom()]
  def detect_toolchains do
    Enum.filter(@known_toolchains, fn tool ->
      tool |> Atom.to_string() |> System.find_executable() != nil
    end)
  end

  @doc "Returns repository metadata for `path` if it has a `.git` entry, or `nil`."
  @spec repo_info(String.t()) :: repo_info() | nil
  def repo_info(path) when is_binary(path) do
    expanded = Path.expand(path)

    case resolve_git_dir(expanded) do
      {:ok, git_dir} ->
        %{
          path: expanded,
          basename: Path.basename(expanded),
          remote_url: read_origin_url(git_dir)
        }

      :error ->
        nil
    end
  end

  @doc """
  Normalizes a Git remote URL so SSH and HTTPS mirrors of the same repository compare equal.
  """
  @spec normalize_remote_url(String.t() | nil) :: String.t() | nil
  def normalize_remote_url(nil), do: nil

  def normalize_remote_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    cond do
      trimmed == "" ->
        nil

      String.starts_with?(trimmed, "file://") ->
        trimmed |> String.trim_leading("file://") |> Path.expand()

      String.starts_with?(trimmed, ["http://", "https://", "ssh://", "git://"]) ->
        normalize_scheme_url(trimmed)

      String.contains?(trimmed, ":") and not String.starts_with?(trimmed, "/") ->
        normalize_scp_url(trimmed)

      true ->
        Path.expand(trimmed)
    end
  end

  @doc """
  Discovers Git repositories from `roots`.

  Each root that is itself a Git repo or worktree is inspected directly; otherwise
  its immediate child directories containing `.git` are included.
  """
  @spec discover_repos([String.t()]) :: [repo_info()]
  def discover_repos(roots) when is_list(roots) do
    roots
    |> Enum.flat_map(&repos_under_root/1)
    |> Enum.uniq_by(& &1.path)
  end

  @doc """
  Matches `capabilities` against `requirements` and returns `{:ok, matched_repo_path | nil}` or `:mismatch`.
  """
  @spec match_requirements(t() | nil, requirement()) :: {:ok, String.t() | nil} | :mismatch
  def match_requirements(nil, _req), do: :mismatch

  def match_requirements(%{draining?: true}, _req), do: :mismatch

  def match_requirements(caps, req) when is_map(caps) and is_map(req) do
    with :ok <- check_platform(caps, Map.get(req, :platform, :any)),
         :ok <- check_toolchains(caps, Map.get(req, :toolchains, [])) do
      match_repo(caps, Map.get(req, :repo))
    end
  end

  @doc "Matches a local `repo` (path or `repo_info`) against `caps.repos`."
  @spec match_repo(t(), repo_info() | String.t() | nil) :: {:ok, String.t() | nil} | :mismatch
  def match_repo(_caps, nil), do: {:ok, nil}

  def match_repo(caps, repo_path) when is_binary(repo_path) do
    target =
      repo_info(repo_path) ||
        %{path: Path.expand(repo_path), basename: Path.basename(repo_path), remote_url: nil}

    match_repo(caps, target)
  end

  def match_repo(caps, %{path: target_path, basename: target_base} = target) do
    repos = Map.get(caps, :repos, [])
    target_url = Map.get(target, :remote_url)

    case find_matching_repo(repos, target_url, Path.expand(target_path), target_base) do
      %{path: matched_path} -> {:ok, matched_path}
      nil -> :mismatch
    end
  end

  @spec find_matching_repo([repo_info()], String.t() | nil, String.t(), String.t()) ::
          repo_info() | nil
  defp find_matching_repo(repos, target_url, target_path, target_base) do
    by_url(repos, target_url) || by_path(repos, target_path) ||
      by_non_conflicting_basename(repos, target_url, target_base)
  end

  @spec by_url([repo_info()], String.t() | nil) :: repo_info() | nil
  defp by_url(_repos, nil), do: nil

  defp by_url(repos, target_url) do
    Enum.find(repos, fn repo -> Map.get(repo, :remote_url) == target_url end)
  end

  @spec by_path([repo_info()], String.t()) :: repo_info() | nil
  defp by_path(repos, target_path) do
    Enum.find(repos, fn repo -> Path.expand(repo.path) == target_path end)
  end

  @spec by_non_conflicting_basename([repo_info()], String.t() | nil, String.t()) ::
          repo_info() | nil
  defp by_non_conflicting_basename(repos, target_url, target_base) do
    Enum.find(repos, fn repo ->
      repo.basename == target_base and
        (is_nil(target_url) or is_nil(Map.get(repo, :remote_url)))
    end)
  end

  @spec check_platform(t(), atom()) :: :ok | :mismatch
  defp check_platform(_caps, :any), do: :ok
  defp check_platform(_caps, nil), do: :ok
  defp check_platform(%{os: os}, platform) when os == platform, do: :ok
  defp check_platform(_caps, _platform), do: :mismatch

  @spec check_toolchains(t(), [atom()]) :: :ok | :mismatch
  defp check_toolchains(_caps, []), do: :ok

  defp check_toolchains(%{toolchains: available}, required) when is_list(available) do
    if Enum.all?(required, &(&1 in available)), do: :ok, else: :mismatch
  end

  @spec repos_under_root(String.t()) :: [repo_info()]
  defp repos_under_root(root) do
    expanded = expand_root(root)

    case repo_info(expanded) do
      %{} = info ->
        [info]

      nil ->
        case File.ls(expanded) do
          {:ok, entries} ->
            entries
            |> Enum.sort()
            |> Enum.map(&Path.join(expanded, &1))
            |> Enum.filter(&File.dir?/1)
            |> Enum.map(&repo_info/1)
            |> Enum.reject(&is_nil/1)

          {:error, _reason} ->
            []
        end
    end
  end

  @spec expand_root(String.t()) :: String.t()
  defp expand_root("~" <> _ = path), do: Path.expand(path)
  defp expand_root(path), do: Path.expand(path)

  @spec resolve_git_dir(String.t()) :: {:ok, String.t()} | :error
  defp resolve_git_dir(repo_root) do
    dot_git = Path.join(repo_root, ".git")

    cond do
      File.dir?(dot_git) ->
        {:ok, dot_git}

      File.regular?(dot_git) ->
        resolve_gitdir_pointer(repo_root, dot_git)

      true ->
        :error
    end
  end

  @spec resolve_gitdir_pointer(String.t(), String.t()) :: {:ok, String.t()} | :error
  defp resolve_gitdir_pointer(repo_root, dot_git) do
    with {:ok, content} <- File.read(dot_git),
         "gitdir:" <> rest <- String.trim(content) do
      git_dir = rest |> String.trim() |> Path.expand(repo_root)
      if File.dir?(git_dir), do: {:ok, common_git_dir(git_dir)}, else: :error
    else
      _ -> :error
    end
  end

  @spec common_git_dir(String.t()) :: String.t()
  defp common_git_dir(git_dir) do
    commondir = Path.join(git_dir, "commondir")

    case File.read(commondir) do
      {:ok, rel} ->
        rel |> String.trim() |> Path.expand(git_dir)

      {:error, _reason} ->
        git_dir
    end
  end

  @spec read_origin_url(String.t()) :: String.t() | nil
  defp read_origin_url(git_dir) do
    config_path = Path.join(git_dir, "config")

    case File.read(config_path) do
      {:ok, content} -> extract_origin_url(content)
      {:error, _reason} -> nil
    end
  end

  @spec extract_origin_url(String.t()) :: String.t() | nil
  defp extract_origin_url(content) do
    content
    |> String.split("\n")
    |> Enum.reduce_while({false, nil}, &step_origin_url_line/2)
    |> elem(1)
  end

  @spec step_origin_url_line(String.t(), {boolean(), String.t() | nil}) ::
          {:cont | :halt, {boolean(), String.t() | nil}}
  defp step_origin_url_line(line, {in_origin?, _acc}) do
    trimmed = String.trim(line)

    cond do
      trimmed == "[remote \"origin\"]" ->
        {:cont, {true, nil}}

      String.starts_with?(trimmed, "[") ->
        if in_origin?, do: {:halt, {false, nil}}, else: {:cont, {false, nil}}

      in_origin? and String.starts_with?(trimmed, "url") ->
        parse_origin_url_line(trimmed)

      true ->
        {:cont, {in_origin?, nil}}
    end
  end

  @spec parse_origin_url_line(String.t()) :: {:cont | :halt, {boolean(), String.t() | nil}}
  defp parse_origin_url_line(trimmed) do
    case String.split(trimmed, "=", parts: 2) do
      [_key, value] -> {:halt, {true, normalize_remote_url(value)}}
      _ -> {:cont, {true, nil}}
    end
  end

  @spec normalize_scheme_url(String.t()) :: String.t()
  defp normalize_scheme_url(url) do
    uri = URI.parse(url)
    host = uri.host || ""
    path = (uri.path || "") |> String.trim_leading("/") |> strip_git_suffix()

    if host == "", do: path, else: String.downcase(host) <> "/" <> path
  end

  @spec normalize_scp_url(String.t()) :: String.t()
  defp normalize_scp_url(url) do
    case String.split(url, ":", parts: 2) do
      [user_host, path] ->
        host = user_host |> String.split("@") |> List.last() |> String.downcase()
        clean_path = path |> String.trim_leading("/") |> strip_git_suffix()
        host <> "/" <> clean_path

      _ ->
        url
    end
  end

  @spec strip_git_suffix(String.t()) :: String.t()
  defp strip_git_suffix(path) do
    path |> String.trim_trailing("/") |> String.trim_trailing(".git")
  end

  @spec normalize_arch(String.t() | nil) :: String.t()
  defp normalize_arch("aarch64"), do: "arm64"
  defp normalize_arch("arm64"), do: "arm64"
  defp normalize_arch("x86_64"), do: "x86_64"
  defp normalize_arch("amd64"), do: "x86_64"
  defp normalize_arch(nil), do: "unknown"
  defp normalize_arch(other), do: other
end
