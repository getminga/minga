defmodule MingaAgent.Tools.Grep do
  @moduledoc """
  Structured content search with a retained canonical item capture and a
  100-record first page.
  """

  alias MingaAgent.Tool.Output
  alias MingaAgent.Tools.DirectoryListing
  alias MingaAgent.Tools.OutputLimit
  alias MingaAgent.Tools.OutputLimit.Result
  alias MingaAgent.Tools.PathIgnore
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxDenial
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SearchRoot

  @type exec_opts :: [
          filter_root: String.t(),
          sandbox_root: String.t(),
          max_output_bytes: pos_integer(),
          timeout_ms: pos_integer(),
          artifact_store: GenServer.server(),
          capture_key: term(),
          sandbox: SandboxPolicy.t(),
          sandbox_backend: module(),
          sandbox_resolver_opts: [SandboxResolver.option()]
        ]

  @doc "Searches content for a plain, explicitly non-retained consumer."
  @spec execute(String.t(), String.t(), map(), exec_opts()) ::
          {:ok, String.t()} | {:error, String.t()}
  def execute(pattern, path, opts \\ %{}, exec_opts \\ [])
      when is_binary(pattern) and is_binary(path) do
    SearchRoot.run(
      pattern,
      path,
      public_opts(opts),
      exec_opts,
      &execute_plain/4,
      :file_or_directory
    )
  end

  @doc "Captures filtered canonical search records once for stable item pagination."
  @spec capture(String.t(), String.t(), map(), exec_opts()) :: SearchRoot.capture_result()
  def capture(pattern, path, %{} = opts, exec_opts) when is_list(exec_opts) do
    SearchRoot.capture(
      "grep",
      pattern,
      path,
      public_opts(opts),
      exec_opts,
      &collect/4,
      :file_or_directory
    )
  end

  @spec public_opts(map()) :: map()
  defp public_opts(opts), do: Map.take(opts, ["glob", "case_sensitive", "context_lines"])

  @spec execute_plain(String.t(), String.t(), map(), exec_opts()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp execute_plain(pattern, path, opts, exec_opts) do
    case collect(pattern, path, opts, exec_opts) do
      {:ok, [], :complete} ->
        {:ok, "No matches found."}

      {:ok, records, :complete} ->
        {:ok, records |> Enum.take(100) |> Enum.join("\n")}

      {:ok, records, {:incomplete, reason}} ->
        {:error, incomplete_message(reason, records)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @typep search_target ::
           {:file, String.t(), String.t(), String.t()} | {:dir, String.t(), String.t()}
  @typep search_query :: {String.t(), String.t() | nil, boolean(), non_neg_integer()}
  @typep limits :: {pos_integer(), pos_integer()}
  @typep sandbox_ctx :: {SandboxPolicy.t(), [SandboxResolver.option()]}
  @typep file_eligibility ::
           {:eligible, String.t()}
           | :ineligible
           | {:incomplete, Output.capture_status()}
           | {:error, String.t()}

  @spec collect(String.t(), String.t(), map(), exec_opts()) :: SearchRoot.collect_result()
  defp collect(pattern, path, opts, exec_opts) do
    query = {
      pattern,
      Map.get(opts, "glob"),
      Map.get(opts, "case_sensitive", true),
      Map.get(opts, "context_lines", 0)
    }

    filter_root = Keyword.get(exec_opts, :filter_root, path)

    limits = {
      Keyword.fetch!(exec_opts, :max_output_bytes),
      Keyword.get(exec_opts, :timeout_ms, OutputLimit.default_timeout_ms())
    }

    target = search_target(path, filter_root)

    with {:ok, sandbox} <- SearchRoot.sandbox_policy(path, exec_opts) do
      sandbox_ctx = {sandbox, SandboxResolver.command_options(exec_opts)}
      run_target(target, query, sandbox_ctx, limits)
    end
  rescue
    error in ErlangError -> {:error, "Search command not found: #{Exception.message(error)}"}
  end

  @spec search_target(String.t(), String.t()) :: search_target()
  defp search_target(path, filter_root) do
    if File.regular?(path) do
      {:file, Path.dirname(path), Path.basename(path), Path.dirname(filter_root)}
    else
      {:dir, path, filter_root}
    end
  end

  @spec run_target(search_target(), search_query(), sandbox_ctx(), limits()) ::
          SearchRoot.collect_result()
  defp run_target(
         {:dir, search_dir, filter_dir},
         {pattern, glob, case_sensitive, context_lines},
         sandbox_ctx,
         {max_bytes, timeout_ms}
       ) do
    {cmd, args} = build_command(pattern, ".", glob, case_sensitive, context_lines)
    run_collect(cmd, args, search_dir, sandbox_ctx, filter_dir, max_bytes, timeout_ms)
  end

  defp run_target(
         {:file, search_dir, file_name, filter_dir} = target,
         {pattern, glob, case_sensitive, context_lines} = query,
         sandbox_ctx,
         {max_bytes, timeout_ms} = limits
       ) do
    case System.find_executable("rg") do
      nil ->
        on_disk_name = on_disk_entry_name(search_dir, file_name)

        # GNU grep ignores --include for explicit file operands, so check basename glob eligibility first.
        if is_nil(glob) or glob_matches?(on_disk_name, glob) do
          {cmd, args} =
            build_grep_command(pattern, on_disk_name, glob, case_sensitive, context_lines)

          run_collect(cmd, args, search_dir, sandbox_ctx, filter_dir, max_bytes, timeout_ms)
        else
          {:ok, [], :complete}
        end

      rg ->
        run_rg_file(rg, target, query, sandbox_ctx, limits)
    end
  end

  @spec glob_matches?(String.t(), String.t()) :: boolean()
  defp glob_matches?(file_name, glob) do
    case glob_to_regex(glob) do
      {:ok, regex} -> Regex.match?(regex, file_name)
      {:error, _} -> true
    end
  end

  @spec glob_to_regex(String.t()) :: {:ok, Regex.t()} | {:error, term()}
  defp glob_to_regex(glob) do
    body =
      glob
      |> String.graphemes()
      |> translate_glob([], false)

    Regex.compile("\\A" <> body <> "\\z")
  end

  @spec translate_glob([String.t()], [String.t()], boolean()) :: String.t()
  defp translate_glob([], acc, _in_class?), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp translate_glob(["\\", char | rest], acc, in_class?),
    do: translate_glob(rest, [Regex.escape(char) | acc], in_class?)

  defp translate_glob(["*" | rest], acc, false), do: translate_glob(rest, [".*" | acc], false)
  defp translate_glob(["?" | rest], acc, false), do: translate_glob(rest, ["." | acc], false)
  defp translate_glob(["[", "!" | rest], acc, false), do: translate_glob(rest, ["[^" | acc], true)
  defp translate_glob(["[" | rest], acc, false), do: translate_glob(rest, ["[" | acc], true)
  defp translate_glob(["]" | rest], acc, true), do: translate_glob(rest, ["]" | acc], false)
  defp translate_glob([char | rest], acc, true), do: translate_glob(rest, [char | acc], true)

  defp translate_glob([char | rest], acc, false),
    do: translate_glob(rest, [Regex.escape(char) | acc], false)

  @spec run_rg_file(String.t(), search_target(), search_query(), sandbox_ctx(), limits()) ::
          SearchRoot.collect_result()
  defp run_rg_file(
         rg,
         {:file, search_dir, file_name, filter_dir},
         {pattern, glob, case_sensitive, context_lines},
         sandbox_ctx,
         {max_bytes, timeout_ms} = limits
       ) do
    # Ripgrep exempts explicit file operands from ignore and glob filtering,
    # so verify directory-walk eligibility on the parent directory first.
    case rg_file_eligible?(rg, search_dir, file_name, glob, sandbox_ctx, limits) do
      {:eligible, on_disk_name} ->
        {cmd, args} =
          build_rg_command(rg, pattern, on_disk_name, glob, case_sensitive, context_lines)

        run_collect(cmd, args, search_dir, sandbox_ctx, filter_dir, max_bytes, timeout_ms)

      :ineligible ->
        {:ok, [], :complete}

      {:incomplete, capture} ->
        {:ok, [], capture}

      {:error, _reason} = error ->
        error
    end
  end

  @spec rg_file_eligible?(
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          sandbox_ctx(),
          limits()
        ) :: file_eligibility()
  defp rg_file_eligible?(rg, search_dir, file_name, glob, sandbox_ctx, limits) do
    with {:eligible, on_disk_name} <-
           rg_lists_file?(rg, search_dir, file_name, nil, sandbox_ctx, limits) do
      if is_binary(glob) do
        rg_lists_file?(rg, search_dir, on_disk_name, glob, sandbox_ctx, limits)
      else
        {:eligible, on_disk_name}
      end
    end
  end

  @spec rg_lists_file?(
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          sandbox_ctx(),
          limits()
        ) :: file_eligibility()
  defp rg_lists_file?(
         rg,
         search_dir,
         file_name,
         glob,
         {sandbox, resolver_opts},
         {max_bytes, timeout_ms}
       ) do
    args =
      Enum.concat([
        ["--files", "--null", "--max-depth", "1"],
        if(glob, do: ["--glob", glob], else: []),
        rg_ignore_args(),
        ["."]
      ])

    case OutputLimit.collect_command(rg, args,
           cd: search_dir,
           stderr_to_stdout: true,
           max_bytes: max_bytes,
           timeout_ms: timeout_ms,
           sandbox: sandbox,
           sandbox_resolver_opts: resolver_opts
         ) do
      %Result{output: output, status: status, capture: :complete} when status in [0, 1] ->
        case listed_entry(output, search_dir, file_name) do
          {:ok, on_disk_name} -> {:eligible, on_disk_name}
          :error -> :ineligible
        end

      %Result{status: status, capture: capture}
      when status in [0, 1, :terminated, :timeout] and capture != :complete ->
        {:incomplete, capture}

      %Result{output: output, status: status} ->
        {:error, failure("Search failed: #{String.trim(output)}", sandbox, resolver_opts, status)}
    end
  end

  @spec on_disk_entry_name(String.t(), String.t()) :: String.t()
  defp on_disk_entry_name(search_dir, file_name) do
    with {:ok, entries} <- File.ls(search_dir),
         {:ok, on_disk_name} <- resolve_listed_entry(entries, search_dir, file_name) do
      on_disk_name
    else
      _ -> file_name
    end
  end

  @spec listed_entry(binary(), String.t(), String.t()) :: {:ok, String.t()} | :error
  defp listed_entry(output, search_dir, file_name) do
    entries =
      output
      |> :binary.split(<<0>>, [:global])
      |> Enum.flat_map(fn
        "" -> []
        entry -> [strip_dot_slash(entry)]
      end)

    resolve_listed_entry(entries, search_dir, file_name)
  end

  @spec resolve_listed_entry([String.t()], String.t(), String.t()) :: {:ok, String.t()} | :error
  defp resolve_listed_entry(entries, search_dir, file_name) do
    if file_name in entries do
      {:ok, file_name}
    else
      case_alias_entry(entries, search_dir, file_name)
    end
  end

  @spec case_alias_entry([String.t()], String.t(), String.t()) :: {:ok, String.t()} | :error
  defp case_alias_entry(entries, search_dir, file_name) do
    with {:ok, target_id} <- entry_identity(Path.join(search_dir, file_name)),
         {:ok, entry} <- find_matching_identity(entries, search_dir, file_name, target_id) do
      {:ok, entry}
    else
      _ -> :error
    end
  end

  @spec find_matching_identity([String.t()], String.t(), String.t(), {integer(), integer()}) ::
          {:ok, String.t()} | :error
  defp find_matching_identity(entries, search_dir, file_name, target_id) do
    normalized = normalized_entry_name(file_name)

    Enum.find_value(entries, :error, fn entry ->
      if normalized_entry_name(entry) == normalized and
           entry_identity(Path.join(search_dir, entry)) == {:ok, target_id} do
        {:ok, entry}
      end
    end)
  end

  @spec normalized_entry_name(String.t()) :: String.t()
  defp normalized_entry_name(name) do
    case :unicode.characters_to_nfc_binary(String.downcase(name)) do
      bin when is_binary(bin) -> bin
      _ -> name
    end
  end

  @spec entry_identity(String.t()) :: {:ok, {non_neg_integer(), non_neg_integer()}} | :error
  defp entry_identity(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{major_device: dev, inode: inode}}
      when is_integer(dev) and is_integer(inode) ->
        {:ok, {dev, inode}}

      _ ->
        :error
    end
  end

  @spec strip_dot_slash(binary()) :: binary()
  defp strip_dot_slash("./" <> rest), do: rest
  defp strip_dot_slash(entry), do: entry

  @spec run_collect(
          String.t(),
          [String.t()],
          String.t(),
          {SandboxPolicy.t(), [SandboxResolver.option()]},
          String.t(),
          pos_integer(),
          pos_integer()
        ) :: SearchRoot.collect_result()
  defp run_collect(cmd, args, path, {sandbox, resolver_opts}, filter_root, max_bytes, timeout_ms) do
    case OutputLimit.collect_command(cmd, args,
           cd: path,
           stderr_to_stdout: true,
           max_bytes: max_bytes,
           timeout_ms: timeout_ms,
           sandbox: sandbox,
           sandbox_resolver_opts: resolver_opts
         ) do
      %Result{output: output, status: status, capture: capture}
      when status in [0, 1, :terminated] ->
        {:ok, filtered_records(output, filter_root, capture), capture}

      %Result{status: :timeout, output: output, capture: capture} ->
        {:ok, filtered_records(output, filter_root, capture), capture}

      %Result{output: output, status: status} ->
        {:error, failure("Search failed: #{String.trim(output)}", sandbox, resolver_opts, status)}
    end
  rescue
    error in ErlangError -> {:error, "Search command not found: #{Exception.message(error)}"}
  end

  @spec filtered_records(binary(), String.t(), Output.capture_status()) :: [String.t()]
  defp filtered_records(output, filter_root, capture) do
    records =
      PathIgnore.filter_grep_lines(
        filter_root,
        OutputLimit.complete_lines(output, capture != :complete)
      )

    if Enum.any?(records, &grep_result_line?/1), do: records, else: []
  end

  # A failed search says when the sandbox probably caused it, so the model does not retry something that can never work.
  @spec failure(String.t(), SandboxPolicy.t(), [SandboxResolver.option()], term()) :: String.t()
  defp failure(message, sandbox, resolver_opts, status) when is_integer(status),
    do: SandboxDenial.annotate(sandbox, status, message, resolver_opts)

  defp failure(message, _sandbox, _resolver_opts, _status), do: message

  @spec build_command(String.t(), String.t(), String.t() | nil, boolean(), non_neg_integer()) ::
          {String.t(), [String.t()]}
  defp build_command(pattern, target, glob, case_sensitive, context_lines) do
    case System.find_executable("rg") do
      nil -> build_grep_command(pattern, target, glob, case_sensitive, context_lines)
      rg -> build_rg_command(rg, pattern, target, glob, case_sensitive, context_lines)
    end
  end

  @spec build_rg_command(
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          boolean(),
          non_neg_integer()
        ) :: {String.t(), [String.t()]}
  defp build_rg_command(rg, pattern, target, glob, case_sensitive, context_lines) do
    args =
      Enum.concat([
        ["--no-heading", "--line-number", "--with-filename", "--color", "never"],
        if(case_sensitive, do: [], else: ["--ignore-case"]),
        if(context_lines > 0, do: ["--context", Integer.to_string(context_lines)], else: []),
        if(glob, do: ["--glob", glob], else: []),
        rg_ignore_args(),
        ["--", pattern, target]
      ])

    {rg, args}
  end

  @spec build_grep_command(
          String.t(),
          String.t(),
          String.t() | nil,
          boolean(),
          non_neg_integer()
        ) :: {String.t(), [String.t()]}
  defp build_grep_command(pattern, target, glob, case_sensitive, context_lines) do
    grep = System.find_executable("grep") || "grep"

    args =
      Enum.concat([
        ["-rn", "-I", "-H"],
        if(case_sensitive, do: [], else: ["-i"]),
        if(context_lines > 0, do: ["-C", Integer.to_string(context_lines)], else: []),
        if(glob, do: ["--include", glob], else: []),
        grep_ignore_args(),
        ["--", pattern, target]
      ])

    {grep, args}
  end

  @spec rg_ignore_args() :: [String.t()]
  defp rg_ignore_args do
    Enum.flat_map(DirectoryListing.ignored_names(), fn name ->
      ["--glob", "!#{name}", "--glob", "!#{name}/**"]
    end)
  end

  @spec grep_ignore_args() :: [String.t()]
  defp grep_ignore_args do
    Enum.flat_map(DirectoryListing.ignored_names(), fn name ->
      ["--exclude", name, "--exclude-dir", name]
    end)
  end

  @spec grep_result_line?(String.t()) :: boolean()
  defp grep_result_line?(line) do
    case Regex.run(~r/^(.*?)([:\-])\d+\2/, line) do
      [_whole, _path, _separator] -> true
      _ -> false
    end
  end

  @spec incomplete_message(Output.incomplete_reason(), [String.t()]) :: String.t()
  defp incomplete_message(reason, records) do
    "Search capture incomplete (#{reason}). Retained prefix:\n#{Enum.join(records, "\n")}"
  end
end
