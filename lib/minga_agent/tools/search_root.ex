defmodule MingaAgent.Tools.SearchRoot do
  @moduledoc "Shared root validation, ignore policy, and retained publication for agent search tools."

  alias MingaAgent.Tool.Output
  alias MingaAgent.Tools.OutputCapture
  alias MingaAgent.Tools.PathIgnore
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxPolicy

  @plain_bytes 51_200
  @capture_bytes 16 * 1_024 * 1_024

  @type target_kind :: :directory | :file_or_directory
  @type search_result :: {:ok, String.t()} | {:error, String.t()}
  @type collect_result ::
          {:ok, [String.t()], Output.capture_status()} | {:error, String.t()}
  @type capture_result :: {:ok, Output.t()} | {:error, Output.t() | term()}
  @type search_fun :: (String.t(), String.t(), map(), keyword() -> search_result())
  @type collect_fun :: (String.t(), String.t(), map(), keyword() -> collect_result())
  @typep query ::
           {tool :: String.t(), pattern :: String.t(), path :: String.t(), options :: map()}
  @typep captured_query ::
           {:ok, {query(), [String.t()], Output.capture_status()}} | {:error, String.t()}

  @doc "Validates a search root, applies ignore policy, and invokes the tool-specific search."
  @spec run(String.t(), String.t(), map(), keyword(), search_fun(), target_kind()) ::
          search_result()
  def run(pattern, path, opts, exec_opts, search_fun, target_kind \\ :directory)
      when is_binary(pattern) and is_binary(path) and is_function(search_fun, 4) and
             target_kind in [:directory, :file_or_directory] do
    exec_opts = Keyword.put_new(exec_opts, :max_output_bytes, @plain_bytes)

    case root_disposition(path, exec_opts, target_kind) do
      :search -> search_fun.(pattern, path, opts, exec_opts)
      :ignored -> {:ok, "No matches found."}
      {:error, _reason} = error -> error
    end
  end

  @doc "Runs collection and retention under one root decision, including explicit empty retention."
  @spec capture(
          String.t(),
          String.t(),
          String.t(),
          map(),
          keyword(),
          collect_fun(),
          target_kind()
        ) :: capture_result()
  def capture(tool, pattern, path, opts, exec_opts, collect_fun, target_kind \\ :directory)
      when is_binary(pattern) and is_binary(path) and is_function(collect_fun, 4) and
             target_kind in [:directory, :file_or_directory] do
    {tool, pattern, path, opts}
    |> collect_for_capture(exec_opts, collect_fun, target_kind)
    |> retain_query_items(exec_opts)
  end

  @doc """
  Returns the sandbox policy a search command runs under.

  A caller-supplied `:sandbox` wins. Otherwise the policy is the sandbox root (falling back to the filter root or search path, and using the parent directory for a file target) mounted read-only: a search reads what any sandboxed command reads, minus the user's `deny_read` paths, and cannot write or reach the network.
  """
  @spec sandbox_policy(String.t(), keyword()) ::
          {:ok, SandboxPolicy.t()} | {:error, String.t()}
  def sandbox_policy(path, exec_opts) when is_binary(path) and is_list(exec_opts) do
    case Keyword.fetch(exec_opts, :sandbox) do
      {:ok, policy} ->
        {:ok, policy}

      :error ->
        root =
          exec_opts
          |> Keyword.get(:sandbox_root, Keyword.get(exec_opts, :filter_root, path))
          |> workspace_dir()

        resolver_opts = SandboxResolver.command_options(exec_opts)

        policy_opts =
          [workspace_access: :read_only] ++ Keyword.take(resolver_opts, [:options_server])

        case SandboxPolicy.for_workspace(root, policy_opts) do
          {:ok, policy} ->
            {:ok, policy}

          {:error, {:invalid_workspace, root}} ->
            {:error, "Command not run: #{root} is not a directory"}
        end
    end
  end

  @spec workspace_dir(String.t()) :: String.t()
  defp workspace_dir(path) do
    if File.regular?(path), do: Path.dirname(path), else: path
  end

  @spec root_disposition(String.t(), keyword(), target_kind()) ::
          :search | :ignored | {:error, String.t()}
  defp root_disposition(path, exec_opts, target_kind) do
    filter_root = Keyword.get(exec_opts, :filter_root, path)

    cond do
      File.dir?(path) ->
        ignored_or_search(filter_root)

      target_kind == :file_or_directory and File.regular?(path) ->
        ignored_or_search(filter_root)

      target_kind == :file_or_directory and File.exists?(path) ->
        {:error, "Path is not a file or directory: #{path}"}

      target_kind == :file_or_directory ->
        {:error, "Path does not exist: #{path}"}

      true ->
        {:error, "Directory does not exist: #{path}"}
    end
  end

  @spec ignored_or_search(String.t()) :: :search | :ignored
  defp ignored_or_search(filter_root) do
    if PathIgnore.ignored_path?(filter_root), do: :ignored, else: :search
  end

  @spec collect_for_capture(query(), keyword(), collect_fun(), target_kind()) :: captured_query()
  defp collect_for_capture(
         {_tool, pattern, path, opts} = query,
         exec_opts,
         collect_fun,
         target_kind
       ) do
    case root_disposition(path, exec_opts, target_kind) do
      :search ->
        exec_opts = Keyword.put_new(exec_opts, :max_output_bytes, @capture_bytes)

        with {:ok, records, capture} <- collect_fun.(pattern, path, opts, exec_opts) do
          {:ok, {query, records, capture}}
        end

      :ignored ->
        {:ok, {query, [], :complete}}

      {:error, _reason} = error ->
        error
    end
  end

  @spec retain_query_items(captured_query(), keyword()) :: capture_result()
  defp retain_query_items({:error, _reason} = error, _exec_opts), do: error

  defp retain_query_items({:ok, {{tool, pattern, path, opts}, records, capture}}, exec_opts) do
    output_opts = [
      visible_items: records,
      capture_status: capture,
      query_identity: JSON.encode!([tool, pattern, path, opts])
    ]

    output_opts =
      if records == [], do: [{:view, "No matches found."} | output_opts], else: output_opts

    OutputCapture.items(
      Keyword.get(exec_opts, :artifact_store),
      Keyword.get(exec_opts, :capture_key),
      records,
      output_opts
    )
  end
end
