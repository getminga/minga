defmodule Minga.Project.ProtectedPaths do
  @moduledoc """
  Single owner of paths that Minga, the Agent, or Git later load as code or instructions.

  A write, edit, delete, or rename touching one of these paths takes effect outside the tool call that made it, at the next start, reload, session, or Git command. Both the Agent's file-tool authorization and the shell command sandbox ask this module rather than maintaining separate lists.

  Protected paths include:

    * the active user configuration selected by `Minga.Config.Loader` (`--config`, `$XDG_CONFIG_HOME/minga/config.exs`, or `~/.config/minga/config.exs`) and its companion user config files (`after.exs`, `gui_settings.exs`, `modules/`, `themes/`, global `AGENTS.md`, global `skills/`), matched by resolved path rather than bare filename so the working-folder boundary stays intact
    * project configuration (`.minga.exs`)
    * project MCP server configuration (`.minga/mcp.json`)
    * project plugins (`.minga/plugins/`)
    * project Agent instructions and skills (`.minga/AGENTS.md` and `.minga/skills/`)
    * project shell trust rules (`.minga/permissions.local.toml`) and `.minga/`
    * Git hooks (`.git/hooks/`) and Git metadata
  """

  alias Minga.Config.Loader
  alias Minga.Git.Metadata, as: GitMetadata
  alias Minga.Project.Root
  alias Minga.Project.Trust

  @max_symlink_depth 40

  @workspace_entry_names [".minga", ".minga.exs", "AGENTS.md", ".agents"]
  @git_entry_names ["hooks", "config"]

  @path_arg_keys ~w(path Path TargetFile file_path destination dest new_path to target source src old_path from file)
  @path_list_keys ~w(paths files)
  @non_file_tools ~w(
    ask_user todo_read todo_write set_worktree move_to_project
    git_stage git_commit job_status job_output job_input job_cancel
    task task_message task_wait list_mcp_tools
  )
  @read_only_tools [
    Minga.Help.Lookup.name()
    | ~w(read_file memory_read fetch_output list_directory find grep fetch_url git_status git_diff git_log diagnostics definition references hover document_symbols workspace_symbols describe_runtime describe_tools produce_rewrite)
  ]

  @typedoc "Why a path is protected."
  @type category ::
          :user_config
          | :project_config
          | :mcp_config
          | :plugins
          | :agent_instructions
          | :agent_skills
          | :project_shell_rules
          | :project_minga_dir
          | :git_hooks
          | :git_metadata

  @typedoc "A protected path match with a plain-English explanation of what the file does and when it takes effect."
  @type match :: %{
          category: category(),
          path: String.t(),
          summary: String.t(),
          effect: String.t()
        }

  @typedoc "Options controlling root and user config resolution."
  @type option ::
          {:project_root, String.t() | nil}
          | {:roots, [String.t()]}
          | {:effect, atom() | nil}
          | {:platform, Trust.platform()}
          | Loader.config_path_opt()

  @doc "Workspace entry names owned by Minga that the command sandbox keeps read-only."
  @spec workspace_entry_names() :: [String.t()]
  def workspace_entry_names, do: @workspace_entry_names

  @doc """
  Returns canonicalized workspace protected paths for `workspace`, including the standard Minga and Agent source paths, directory-level `AGENTS.md` files in the tree, and the resolved targets of any symlinked project sources that Minga, the Agent, or MCP loaders read.
  """
  @spec workspace_protected_paths(String.t(), [option()]) :: [String.t()]
  def workspace_protected_paths(workspace, opts \\ [])
      when is_binary(workspace) and is_list(opts) do
    canon_workspace = canonical_allow_missing(Path.expand(workspace))
    ci? = case_insensitive?(opts)

    canon_workspace
    |> workspace_target_specs(ci?)
    |> Enum.map(fn {path, _kind} -> path end)
    |> Enum.uniq()
  end

  @doc """
  Returns canonicalized user configuration and workspace protected paths that overlap any directory in `writable_roots`.

  Covers overlap in both directions (a protected target inside a writable root, and a writable root contained inside a protected directory), across user configuration and every known workspace (including sibling worktrees or projects admitted to `writable_roots`).
  """
  @spec protected_paths_in([String.t()], [option()]) :: [String.t()]
  def protected_paths_in(writable_roots, opts \\ [])
      when is_list(writable_roots) and is_list(opts) do
    canon_roots = Enum.map(writable_roots, &canonical_allow_missing(Path.expand(&1)))
    ci? = case_insensitive?(opts)
    user_paths = user_config_paths_in(writable_roots, opts)

    workspace_paths =
      canon_roots
      |> known_workspaces(opts)
      |> Enum.flat_map(&workspace_paths_overlapping(&1, canon_roots, ci?))

    Enum.uniq(user_paths ++ workspace_paths)
  end

  @spec known_workspaces([String.t()], [option()]) :: [String.t()]
  defp known_workspaces(canon_roots, opts) do
    explicit_roots =
      opts
      |> Keyword.get(:roots, [])
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.map(&canonical_allow_missing(Path.expand(&1)))

    admitted_projects = Enum.filter(canon_roots, &workspace_dir?/1)

    (explicit_roots ++ admitted_projects)
    |> Enum.uniq()
  end

  @spec workspace_dir?(String.t()) :: boolean()
  defp workspace_dir?(dir) do
    File.dir?(dir) and
      Enum.any?(
        ~w(.git .minga .minga.exs AGENTS.md .agents),
        &match?({:ok, _}, File.lstat(Path.join(dir, &1)))
      )
  end

  @spec workspace_paths_overlapping(String.t(), [String.t()], boolean()) :: [String.t()]
  defp workspace_paths_overlapping(ws, canon_roots, ci?) do
    if Enum.any?(canon_roots, &paths_overlap?(ws, &1, ci?)) do
      specs = workspace_target_specs(ws, ci?)

      overlapped =
        Enum.flat_map(specs, fn {target, kind} ->
          overlapping_protected_paths({target, :project_config, kind}, canon_roots, ci?)
        end)

      external_resolved = external_resolved_targets(ws, true, ci?)
      Enum.uniq(overlapped ++ external_resolved)
    else
      []
    end
  end

  @spec external_resolved_targets(String.t(), boolean(), boolean()) :: [String.t()]
  defp external_resolved_targets(ws, true, ci?) do
    ws
    |> resolved_project_source_targets(ci?)
    |> Enum.map(&elem(&1, 0))
  end

  @spec workspace_target_specs(String.t(), boolean()) :: [{String.t(), :file | :dir}]
  defp workspace_target_specs(canon_workspace, ci?) do
    agents_dir = Path.join(canon_workspace, ".agents")

    agents_path =
      if File.dir?(agents_dir),
        do: Path.join(agents_dir, "skills"),
        else: agents_dir

    static_specs = [
      {Path.join(canon_workspace, ".minga"), :dir},
      {Path.join(canon_workspace, ".minga.exs"), :file},
      {Path.join(canon_workspace, "AGENTS.md"), :file},
      {agents_path, :dir}
    ]

    deep_agents = discover_agents_md(canon_workspace, ci?)

    deep_specs = Enum.map(deep_agents, &{&1, :file})

    resolved_specs =
      canon_workspace
      |> resolved_project_source_targets(ci?, deep_agents)
      |> Enum.map(fn {target, _category, kind} -> {target, kind} end)

    Enum.uniq_by(static_specs ++ deep_specs ++ resolved_specs, &elem(&1, 0))
  end

  @spec paths_overlap?(String.t(), String.t(), boolean()) :: boolean()
  defp paths_overlap?(left, right, ci?),
    do: inside_or_equal?(left, right, ci?) or inside_or_equal?(right, left, ci?)

  @doc "Git directory entry names that the command sandbox keeps read-only."
  @spec git_entry_names() :: [String.t()]
  def git_entry_names, do: @git_entry_names

  @doc """
  Returns canonicalized user configuration paths that overlap any directory in `writable_roots`.

  Covers overlap in both directions: a protected target inside a writable root, and a writable root contained inside a protected directory. Used by the command sandbox so a writable workspace or `write_paths` rule covering or nested inside a user configuration directory still keeps it read-only.
  """
  @spec user_config_paths_in([String.t()], [option()]) :: [String.t()]
  def user_config_paths_in(writable_roots, opts \\ [])
      when is_list(writable_roots) and is_list(opts) do
    canon_roots = Enum.map(writable_roots, &canonical_allow_missing(Path.expand(&1)))
    ci? = case_insensitive?(opts)
    targets = user_config_targets(opts)

    overlapped = Enum.flat_map(targets, &overlapping_protected_paths(&1, canon_roots, ci?))
    external_modules = external_user_module_targets(opts, canon_roots, ci?)

    Enum.uniq(overlapped ++ external_modules)
  end

  @spec external_user_module_targets([option()], [String.t()], boolean()) :: [String.t()]
  defp external_user_module_targets(opts, canon_roots, ci?) do
    loader_opts =
      Keyword.take(opts, [:loader, :config_home, :cli_startup_flags, :xdg_config_home, :home])

    %{config_dir: config_dir, modules_dir: modules_dir} = Loader.selected_config(loader_opts)

    [modules_dir, Path.join(config_dir, "modules")]
    |> Enum.uniq()
    |> Enum.flat_map(&module_targets_if_dir_overlaps(&1, canon_roots, ci?))
  end

  @spec module_targets_if_dir_overlaps(String.t(), [String.t()], boolean()) :: [String.t()]
  defp module_targets_if_dir_overlaps(dir, canon_roots, ci?) do
    canon_dir = canonical_allow_missing(dir)

    if Enum.any?(
         canon_roots,
         &(paths_overlap?(dir, &1, ci?) or paths_overlap?(canon_dir, &1, ci?))
       ) do
      compiled_module_targets(dir)
      |> Enum.map(fn {target, _cat, _kind} -> target end)
    else
      []
    end
  end

  @spec overlapping_protected_paths(
          {String.t(), category(), :file | :dir},
          [String.t()],
          boolean()
        ) :: [String.t()]
  defp overlapping_protected_paths({target, _category, kind}, canon_roots, ci?) do
    canon_target = canonical_allow_missing(target)

    Enum.flat_map(canon_roots, fn canon_root ->
      overlapping_pair_hits(target, canon_target, kind, canon_root, ci?)
    end)
  end

  @spec overlapping_pair_hits(String.t(), String.t(), :file | :dir, String.t(), boolean()) ::
          [String.t()]
  defp overlapping_pair_hits(target, canon_target, kind, canon_root, ci?) do
    target_hits = if inside_or_equal?(target, canon_root, ci?), do: [target], else: []

    canon_hits =
      cond do
        inside_or_equal?(canon_target, canon_root, ci?) ->
          [canon_target]

        kind == :dir and inside_or_equal?(canon_root, canon_target, ci?) ->
          [canon_target, canon_root]

        true ->
          []
      end

    Enum.uniq(target_hits ++ canon_hits)
  end

  @doc """
  Classifies `path` if it touches a protected location, or returns `nil`.

  Resolves symlinks (including intermediate links and dangling links), different spellings, and case differences on case-insensitive platforms. Missing files (such as an uncreated `--config` file or `.minga.exs`) are resolved through their existing ancestors.
  """
  @spec classify(String.t(), [option()]) :: match() | nil
  def classify(path, opts \\ []) when is_binary(path) and is_list(opts) do
    if valid_path_string?(path) do
      roots = resolve_roots(opts)
      candidates = candidate_paths(path, List.first(roots))

      if candidates == [] do
        nil
      else
        check_user_config(candidates, opts) ||
          check_workspace_paths(candidates, roots, opts) ||
          check_git_paths(candidates, roots, opts)
      end
    else
      nil
    end
  end

  @doc """
  True when `tool_name` with `args` is a file/path mutation tool whose path arguments should be checked against protected paths.
  """
  @spec path_tool_call?(String.t(), map(), [option()]) :: boolean()
  def path_tool_call?(tool_name, args, opts \\ [])
      when is_binary(tool_name) and is_map(args) and is_list(opts) do
    norm_args = Map.new(args, fn {k, v} -> {to_string(k), v} end)

    cond do
      Keyword.get(opts, :effect) == :read_only -> false
      tool_name in @read_only_tools or tool_name in @non_file_tools -> false
      tool_name in ["shell", "move_to_project"] -> false
      tool_name == "code_actions" and is_nil(Map.get(norm_args, "apply")) -> false
      true -> true
    end
  end

  @doc """
  Returns a protected match when `tool_name` with `args` touches a protected path, or `nil`.

  Read-only tools return `nil`. `code_actions` is checked only when `apply` is set. `shell` is checked when `write_paths` targets or opens a directory containing a protected path.
  """
  @spec for_tool_call(String.t(), map(), [option()]) :: match() | nil
  def for_tool_call(tool_name, args, opts \\ [])
      when is_binary(tool_name) and is_map(args) and is_list(opts) do
    norm_args = Map.new(args, fn {k, v} -> {to_string(k), v} end)

    cond do
      Keyword.get(opts, :effect) == :read_only ->
        nil

      tool_name in @read_only_tools or tool_name in @non_file_tools ->
        nil

      tool_name == "code_actions" and is_nil(Map.get(norm_args, "apply")) ->
        nil

      tool_name == "shell" ->
        check_shell_write_paths(norm_args, opts)

      true ->
        norm_args
        |> extract_path_args()
        |> Enum.find_value(&classify(&1, opts))
    end
  end

  @doc """
  True when `candidate` resolves to the same protected target as `approved_path`.
  """
  @spec same_target?(String.t() | nil, String.t(), [option()]) :: boolean()
  def same_target?(nil, _candidate, _opts), do: false

  def same_target?(approved_path, candidate, opts)
      when is_binary(approved_path) and is_binary(candidate) and is_list(opts) do
    base = List.first(resolve_roots(opts))
    left = candidate_paths(approved_path, base)
    right = candidate_paths(candidate, base)
    ci? = case_insensitive?(opts)

    Enum.any?(left, fn l ->
      Enum.any?(right, &paths_equal?(l, &1, ci?))
    end)
  end

  @doc """
  Approval card lines explaining what the protected file does and when changes take effect.
  """
  @spec approval_lines(match()) :: [String.t()]
  def approval_lines(%{summary: summary, effect: effect}) do
    ["#{summary}: #{effect}"]
  end

  # ── Explanation Copy ────────────────────────────────────────────────────────

  @spec build_match(category(), String.t()) :: match()
  defp build_match(category, path) do
    {summary, effect} = describe(category)
    %{category: category, path: path, summary: summary, effect: effect}
  end

  @spec describe(category()) :: {String.t(), String.t()}
  defp describe(:user_config) do
    {"User configuration",
     "Minga runs this file as Elixir code when Minga starts or reloads config."}
  end

  defp describe(:project_config) do
    {"Project configuration (.minga.exs)",
     "Minga runs this file as Elixir code when the project opens or reloads config."}
  end

  defp describe(:mcp_config) do
    {"Project MCP configuration (.minga/mcp.json)",
     "Minga starts the MCP servers listed here when the project opens or reloads config."}
  end

  defp describe(:plugins) do
    {"Project plugins (.minga/plugins/)",
     "Minga loads and compiles code from this folder when the project opens."}
  end

  defp describe(:agent_instructions) do
    {"Agent instructions",
     "The Agent loads these instructions into its system prompt when a session starts."}
  end

  defp describe(:agent_skills) do
    {"Agent skills",
     "The Agent loads these skill instructions when matching prompts or /skill commands run."}
  end

  defp describe(:project_shell_rules) do
    {"Project shell trust rules (.minga/permissions.local.toml)",
     "Minga loads these saved shell trust rules for this project on future tool calls."}
  end

  defp describe(:project_minga_dir) do
    {"Minga project directory (.minga/)",
     "Minga loads configuration, plugins, MCP servers, and Agent instructions from this folder when the project opens."}
  end

  defp describe(:git_hooks) do
    {"Git hooks (.git/hooks/)",
     "Git runs scripts in this folder automatically during commits and other Git commands."}
  end

  defp describe(:git_metadata) do
    {"Git metadata",
     "Git reads configuration and repository pointers from this path on Git commands."}
  end

  # ── User Configuration Matching ─────────────────────────────────────────────

  @spec check_user_config([String.t()], [option()]) :: match() | nil
  defp check_user_config(candidates, opts) do
    ci? = case_insensitive?(opts)

    Enum.find_value(user_config_targets(opts), fn {target, category, kind} ->
      canon_target = canonical_allow_missing(target)

      if match_target?(candidates, canon_target, kind, ci?) do
        build_match(category, canon_target)
      end
    end)
  end

  @spec match_target?([String.t()], String.t(), :file | :dir, boolean()) :: boolean()
  defp match_target?(candidates, canon_target, :file, ci?) do
    Enum.any?(candidates, &paths_equal?(&1, canon_target, ci?))
  end

  defp match_target?(candidates, canon_target, :dir, ci?) do
    Enum.any?(candidates, &inside_or_equal?(&1, canon_target, ci?))
  end

  @spec user_config_targets([option()]) :: [{String.t(), category(), :file | :dir}]
  defp user_config_targets(opts) do
    loader_opts =
      Keyword.take(opts, [:loader, :config_home, :cli_startup_flags, :xdg_config_home, :home])

    %{path: selected_path, config_dir: config_dir, modules_dir: modules_dir} =
      Loader.selected_config(loader_opts)

    selected_dir = Path.dirname(selected_path)
    config_modules_dir = Path.join(config_dir, "modules")

    static_targets = [
      {selected_path, :user_config, :file},
      {modules_dir, :user_config, :dir},
      {canonical_allow_missing(modules_dir), :user_config, :dir},
      {Path.join(selected_dir, "after.exs"), :user_config, :file},
      {Path.join(selected_dir, "gui_settings.exs"), :user_config, :file},
      {Path.join(config_dir, "config.exs"), :user_config, :file},
      {Path.join(config_dir, "after.exs"), :user_config, :file},
      {Path.join(config_dir, "gui_settings.exs"), :user_config, :file},
      {config_modules_dir, :user_config, :dir},
      {Path.join(config_dir, "themes"), :user_config, :dir},
      {Path.join(config_dir, "AGENTS.md"), :agent_instructions, :file},
      {Path.join(config_dir, "skills"), :agent_skills, :dir}
    ]

    module_targets =
      [modules_dir, config_modules_dir]
      |> Enum.uniq()
      |> Enum.flat_map(&compiled_module_targets/1)

    (static_targets ++ module_targets)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  @spec compiled_module_targets(String.t()) :: [{String.t(), category(), :file}]
  defp compiled_module_targets(modules_dir) do
    modules_dir
    |> list_dir_entries()
    |> Enum.filter(&String.ends_with?(&1, ".ex"))
    |> Enum.flat_map(fn file ->
      raw = Path.join(modules_dir, file)
      [{raw, :user_config, :file}, {canonical_allow_missing(raw), :user_config, :file}]
    end)
  end

  # ── Workspace Protected Paths ───────────────────────────────────────────────

  @spec check_workspace_paths([String.t()], [String.t()], [option()]) :: match() | nil
  defp check_workspace_paths(candidates, roots, opts) do
    ci? = case_insensitive?(opts)

    Enum.find_value(roots, fn root ->
      canon_root = canonical_allow_missing(Path.expand(root))

      check_candidates_in_root(candidates, canon_root, ci?) ||
        check_resolved_project_sources(candidates, canon_root, ci?)
    end)
  end

  @spec check_candidates_in_root([String.t()], String.t(), boolean()) :: match() | nil
  defp check_candidates_in_root(candidates, canon_root, ci?) do
    Enum.find_value(candidates, fn candidate ->
      if strictly_inside?(candidate, canon_root, ci?) do
        relative = relative_to(candidate, canon_root, ci?)
        classify_workspace_segments(Path.split(relative), candidate, ci?)
      end
    end)
  end

  @spec classify_workspace_segments([String.t()], String.t(), boolean()) :: match() | nil
  defp classify_workspace_segments(segments, candidate, ci?) do
    normalized = normalize_segments(segments, ci?)
    agents_md = if ci?, do: "agents.md", else: "AGENTS.md"

    classify_minga_segments(normalized, candidate, agents_md) ||
      classify_skills_or_agents(normalized, candidate, agents_md)
  end

  @spec normalize_segments([String.t()], boolean()) :: [String.t()]
  defp normalize_segments(segments, true), do: Enum.map(segments, &String.downcase/1)
  defp normalize_segments(segments, false), do: segments

  @spec classify_minga_segments([String.t()], String.t(), String.t()) :: match() | nil
  defp classify_minga_segments([".minga.exs"], candidate, _agents_md),
    do: build_match(:project_config, candidate)

  defp classify_minga_segments([".minga"], candidate, _agents_md),
    do: build_match(:project_minga_dir, candidate)

  defp classify_minga_segments([".minga", "mcp.json"], candidate, _agents_md),
    do: build_match(:mcp_config, candidate)

  defp classify_minga_segments([".minga", "plugins" | _rest], candidate, _agents_md),
    do: build_match(:plugins, candidate)

  defp classify_minga_segments([".minga", agents_md], candidate, agents_md),
    do: build_match(:agent_instructions, candidate)

  defp classify_minga_segments([".minga", "skills" | _rest], candidate, _agents_md),
    do: build_match(:agent_skills, candidate)

  defp classify_minga_segments([".minga", "permissions.local.toml"], candidate, _agents_md),
    do: build_match(:project_shell_rules, candidate)

  defp classify_minga_segments([".minga" | _rest], candidate, _agents_md),
    do: build_match(:project_minga_dir, candidate)

  defp classify_minga_segments(_segments, _candidate, _agents_md), do: nil

  @spec classify_skills_or_agents([String.t()], String.t(), String.t()) :: match() | nil
  defp classify_skills_or_agents([".agents", "skills" | _rest], candidate, _agents_md),
    do: build_match(:agent_skills, candidate)

  defp classify_skills_or_agents(_segments, candidate, agents_md) do
    basename = Path.basename(candidate)
    normalized_base = if agents_md == "agents.md", do: String.downcase(basename), else: basename
    if normalized_base == agents_md, do: build_match(:agent_instructions, candidate)
  end

  @spec check_resolved_project_sources([String.t()], String.t(), boolean()) :: match() | nil
  defp check_resolved_project_sources(candidates, canon_root, ci?) do
    canon_root
    |> resolved_project_source_targets(ci?)
    |> Enum.find_value(fn {target, category, kind} ->
      if match_target?(candidates, target, kind, ci?), do: build_match(category, target)
    end)
  end

  @spec resolved_project_source_targets(String.t(), boolean(), [String.t()] | nil) ::
          [{String.t(), category(), :file | :dir}]
  defp resolved_project_source_targets(canon_root, ci?, precomputed_agents \\ nil) do
    minga_dir = Path.join(canon_root, ".minga")
    canon_minga = resolve_if_present(minga_dir)

    base_targets = [
      {resolve_if_present(Path.join(canon_root, ".minga.exs")), :project_config, :file},
      {canon_minga, :project_minga_dir, :dir},
      {resolve_if_present(Path.join(minga_dir, "mcp.json")), :mcp_config, :file},
      {resolve_child_if_present(canon_minga, "mcp.json"), :mcp_config, :file},
      {resolve_if_present(Path.join(minga_dir, "AGENTS.md")), :agent_instructions, :file},
      {resolve_child_if_present(canon_minga, "AGENTS.md"), :agent_instructions, :file},
      {resolve_if_present(Path.join(canon_root, "AGENTS.md")), :agent_instructions, :file}
    ]

    deep_agent_targets =
      (precomputed_agents || discover_agents_md(canon_root, ci?))
      |> Enum.map(&{&1, :agent_instructions, :file})

    dir_targets =
      Enum.flat_map(
        [
          {Path.join(minga_dir, "plugins"), :plugins},
          {child_if_present(canon_minga, "plugins"), :plugins},
          {Path.join(minga_dir, "skills"), :agent_skills},
          {child_if_present(canon_minga, "skills"), :agent_skills},
          {Path.join([canon_root, ".agents", "skills"]), :agent_skills}
        ],
        &resolved_dir_and_children/1
      )

    (base_targets ++ deep_agent_targets ++ dir_targets)
    |> Enum.reject(fn {target, _category, _kind} -> is_nil(target) end)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  @spec resolved_dir_and_children({String.t() | nil, category()}) ::
          [{String.t(), category(), :file | :dir}]
  defp resolved_dir_and_children({nil, _category}), do: []

  defp resolved_dir_and_children({dir, category}) do
    case resolve_if_present(dir) do
      nil ->
        []

      canon_dir ->
        {targets, _visited} = collect_resolved_tree(canon_dir, category, MapSet.new(), [])
        Enum.reverse(targets)
    end
  end

  @spec collect_resolved_tree(
          String.t(),
          category(),
          MapSet.t(tuple()),
          [{String.t(), category(), :file | :dir}]
        ) :: {[{String.t(), category(), :file | :dir}], MapSet.t(tuple())}
  defp collect_resolved_tree(path, category, visited, acc) do
    canon = canonical_allow_missing(path)

    case File.stat(canon) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        collect_resolved_dir(canon, stat, category, visited, acc)

      {:ok, _file_stat} ->
        {[{canon, category, :file} | acc], visited}

      {:error, _reason} ->
        {[{canon, category, :dir} | acc], visited}
    end
  end

  @spec collect_resolved_dir(
          String.t(),
          File.Stat.t(),
          category(),
          MapSet.t(tuple()),
          [{String.t(), category(), :file | :dir}]
        ) :: {[{String.t(), category(), :file | :dir}], MapSet.t(tuple())}
  defp collect_resolved_dir(canon, stat, category, visited, acc) do
    id = dir_identity(stat)

    if MapSet.member?(visited, id) do
      {[{canon, category, :dir} | acc], visited}
    else
      visited = MapSet.put(visited, id)
      acc = [{canon, category, :dir} | acc]

      canon
      |> list_dir_entries()
      |> Enum.reduce({acc, visited}, fn entry, {a, v} ->
        collect_resolved_tree(Path.join(canon, entry), category, v, a)
      end)
    end
  end

  @spec list_dir_entries(String.t()) :: [String.t()]
  defp list_dir_entries(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _reason} -> []
    end
  end

  @spec resolve_if_present(String.t()) :: String.t() | nil
  defp resolve_if_present(path) do
    case File.lstat(path) do
      {:ok, _stat} -> canonical_allow_missing(path)
      {:error, _reason} -> nil
    end
  end

  @spec child_if_present(String.t() | nil, String.t()) :: String.t() | nil
  defp child_if_present(nil, _name), do: nil
  defp child_if_present(dir, name), do: Path.join(dir, name)

  @spec resolve_child_if_present(String.t() | nil, String.t()) :: String.t() | nil
  defp resolve_child_if_present(nil, _name), do: nil
  defp resolve_child_if_present(dir, name), do: resolve_if_present(Path.join(dir, name))

  @skipped_agent_dirs ~w(.git node_modules _build deps .expert .elixir_ls)

  @spec discover_agents_md(String.t(), boolean()) :: [String.t()]
  defp discover_agents_md(canon_workspace, ci?) do
    case File.stat(canon_workspace) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        visited = MapSet.new([dir_identity(stat)])
        {found, _visited} = scan_agents_md_dir(canon_workspace, ci?, visited, [])
        Enum.uniq(found)

      _missing_or_file ->
        []
    end
  end

  @spec scan_agents_md_dir(String.t(), boolean(), MapSet.t(tuple()), [String.t()]) ::
          {[String.t()], MapSet.t(tuple())}
  defp scan_agents_md_dir(dir, ci?, visited, acc) do
    case File.ls(dir) do
      {:ok, entries} ->
        scan_agents_md_entries(dir, entries, ci?, visited, acc)

      {:error, _reason} ->
        {acc, visited}
    end
  end

  @spec scan_agents_md_entries(
          String.t(),
          [String.t()],
          boolean(),
          MapSet.t(tuple()),
          [String.t()]
        ) :: {[String.t()], MapSet.t(tuple())}
  defp scan_agents_md_entries(dir, entries, ci?, visited, acc) do
    if "CACHEDIR.TAG" in entries do
      {acc, visited}
    else
      Enum.reduce(entries, {acc, visited}, fn entry, {a, v} ->
        descend_agents_md_entry(dir, entry, ci?, v, a)
      end)
    end
  end

  @spec visit_agents_md_entry_name(String.t(), String.t(), boolean(), [String.t()]) ::
          [String.t()]
  defp visit_agents_md_entry_name(dir, entry, ci?, acc) do
    if agents_md_name?(entry, ci?) do
      full = Path.join(dir, entry)
      [full, canonical_allow_missing(full) | acc]
    else
      acc
    end
  end

  @spec descend_agents_md_entry(
          String.t(),
          String.t(),
          boolean(),
          MapSet.t(tuple()),
          [String.t()]
        ) :: {[String.t()], MapSet.t(tuple())}
  defp descend_agents_md_entry(_dir, entry, _ci?, visited, acc)
       when entry in @skipped_agent_dirs,
       do: {acc, visited}

  defp descend_agents_md_entry(dir, entry, ci?, visited, acc) do
    if agents_md_name?(entry, ci?) do
      {visit_agents_md_entry_name(dir, entry, ci?, acc), visited}
    else
      descend_if_unvisited_dir(Path.join(dir, entry), ci?, visited, acc)
    end
  end

  @spec descend_if_unvisited_dir(
          String.t(),
          boolean(),
          MapSet.t(tuple()),
          [String.t()]
        ) :: {[String.t()], MapSet.t(tuple())}
  defp descend_if_unvisited_dir(path, ci?, visited, acc) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        descend_dir_if_unvisited(path, stat, ci?, visited, acc)

      {:ok, %File.Stat{type: :symlink}} ->
        {check_symlink_dir_agents_md(path, ci?, acc), visited}

      _other ->
        {acc, visited}
    end
  end

  @spec descend_dir_if_unvisited(
          String.t(),
          File.Stat.t(),
          boolean(),
          MapSet.t(tuple()),
          [String.t()]
        ) :: {[String.t()], MapSet.t(tuple())}
  defp descend_dir_if_unvisited(path, stat, ci?, visited, acc) do
    id = dir_identity(stat)

    if MapSet.member?(visited, id) do
      {acc, visited}
    else
      scan_agents_md_dir(path, ci?, MapSet.put(visited, id), acc)
    end
  end

  @spec check_symlink_dir_agents_md(String.t(), boolean(), [String.t()]) :: [String.t()]
  defp check_symlink_dir_agents_md(path, ci?, acc) do
    path
    |> list_dir_entries()
    |> Enum.reduce(acc, fn entry, a ->
      visit_agents_md_entry_name(path, entry, ci?, a)
    end)
  end

  @spec agents_md_name?(String.t(), boolean()) :: boolean()
  defp agents_md_name?(name, true), do: String.downcase(name) == "agents.md"
  defp agents_md_name?("AGENTS.md", false), do: true
  defp agents_md_name?(_name, false), do: false

  @spec dir_identity(File.Stat.t()) :: tuple()
  defp dir_identity(%File.Stat{major_device: maj, minor_device: min, inode: ino}),
    do: {maj, min, ino}

  # ── Git Hooks & Metadata ────────────────────────────────────────────────────

  @spec check_git_paths([String.t()], [String.t()], [option()]) :: match() | nil
  defp check_git_paths(candidates, roots, opts) do
    ci? = case_insensitive?(opts)
    Enum.find_value(roots, &match_git_root(candidates, &1, ci?))
  end

  @spec match_git_root([String.t()], String.t(), boolean()) :: match() | nil
  defp match_git_root(candidates, root, ci?) do
    if GitMetadata.protected_paths?(root, candidates) do
      category =
        if git_hooks_path?(candidates, root, ci?), do: :git_hooks, else: :git_metadata

      build_match(category, hd(candidates))
    end
  end

  @spec git_hooks_path?([String.t()], String.t(), boolean()) :: boolean()
  defp git_hooks_path?(candidates, root, ci?) do
    git_dirs =
      [GitMetadata.directory(root) | common_git_dir(root)]
      |> Enum.map(&canonical_allow_missing(Path.expand(&1)))
      |> Enum.uniq()

    Enum.any?(candidates, fn candidate ->
      hooks_segment?(candidate) or
        Enum.any?(git_dirs, fn git_dir ->
          inside_or_equal?(candidate, Path.join(git_dir, "hooks"), ci?)
        end)
    end)
  end

  @spec common_git_dir(String.t()) :: [String.t()]
  defp common_git_dir(root) do
    case GitMetadata.common_directory(root) do
      {:ok, common} -> [common]
      {:error, _reason} -> []
    end
  end

  @spec hooks_segment?(String.t()) :: boolean()
  defp hooks_segment?(path) do
    segments = path |> Path.split() |> Enum.map(&String.downcase/1)
    hooks_after_git?(segments)
  end

  @spec hooks_after_git?([String.t()]) :: boolean()
  defp hooks_after_git?([".git", "hooks" | _rest]), do: true
  defp hooks_after_git?([_head | rest]), do: hooks_after_git?(rest)
  defp hooks_after_git?([]), do: false

  # ── Shell write_paths ───────────────────────────────────────────────────────

  @spec check_shell_write_paths(map(), [option()]) :: match() | nil
  defp check_shell_write_paths(args, opts) do
    case Map.get(args, "write_paths") do
      paths when is_list(paths) ->
        home = shell_home(opts)
        workspace = List.first(resolve_roots(opts)) || "/"
        user_targets = user_config_targets(opts)

        Enum.find_value(paths, fn entry ->
          check_shell_write_entry(entry, home, workspace, user_targets, opts)
        end)

      _other ->
        nil
    end
  end

  @spec check_shell_write_entry(
          term(),
          String.t() | nil,
          String.t(),
          [{String.t(), category(), :file | :dir}],
          [option()]
        ) :: match() | nil
  defp check_shell_write_entry(entry, home, workspace, user_targets, opts)
       when is_binary(entry) do
    trimmed = entry |> String.trim() |> String.trim_trailing("/**")

    if trimmed != "" and not String.contains?(trimmed, ["*", "?", "[", "{"]) do
      resolve_and_check_shell_entry(trimmed, home, workspace, user_targets, opts)
    else
      nil
    end
  end

  defp check_shell_write_entry(_entry, _home, _workspace, _user_targets, _opts), do: nil

  @spec resolve_and_check_shell_entry(
          String.t(),
          String.t() | nil,
          String.t(),
          [{String.t(), category(), :file | :dir}],
          [option()]
        ) :: match() | nil
  defp resolve_and_check_shell_entry(trimmed, home, workspace, user_targets, opts) do
    case resolve_shell_prefix(trimmed, home, workspace) do
      {:ok, resolved} ->
        classify(resolved, opts) ||
          check_shell_covers_protected(resolved, workspace, user_targets, opts)

      :error ->
        nil
    end
  end

  # Checks whether a `write_paths` directory entry opens a parent containing a protected target
  # (for example `write_paths: ["~/.config/minga"]` or `write_paths: [".git"]`).
  # Does not trigger on the workspace root itself, which `SandboxPolicy` keeps protected inside.
  @spec check_shell_covers_protected(
          String.t(),
          String.t(),
          [{String.t(), category(), :file | :dir}],
          [option()]
        ) :: match() | nil
  defp check_shell_covers_protected(resolved, workspace, user_targets, opts) do
    canon_resolved = canonical_allow_missing(resolved)
    canon_workspace = canonical_allow_missing(Path.expand(workspace))
    ci? = case_insensitive?(opts)

    if paths_equal?(canon_resolved, canon_workspace, ci?) do
      nil
    else
      project_targets =
        opts
        |> resolve_roots()
        |> Enum.flat_map(
          &resolved_project_source_targets(canonical_allow_missing(Path.expand(&1)), ci?)
        )

      find_covered_target(user_targets ++ project_targets, canon_resolved, ci?)
    end
  end

  @spec find_covered_target([{String.t(), category(), :file | :dir}], String.t(), boolean()) ::
          match() | nil
  defp find_covered_target(targets, canon_resolved, ci?) do
    Enum.find_value(targets, fn {target, category, kind} ->
      canon_target = canonical_allow_missing(target)

      if inside_or_equal?(canon_target, canon_resolved, ci?) or
           (kind == :dir and inside_or_equal?(canon_resolved, canon_target, ci?)) do
        build_match(category, canon_target)
      end
    end)
  end

  @spec resolve_shell_prefix(String.t(), String.t() | nil, String.t()) ::
          {:ok, String.t()} | :error
  defp resolve_shell_prefix("//" <> rest, _home, _workspace), do: {:ok, "/" <> rest}
  defp resolve_shell_prefix("/" <> _rest = absolute, _home, _workspace), do: {:ok, absolute}

  defp resolve_shell_prefix("~/" <> rest, home, _workspace) when is_binary(home),
    do: {:ok, Path.join(home, rest)}

  defp resolve_shell_prefix("~", home, _workspace) when is_binary(home), do: {:ok, home}
  defp resolve_shell_prefix("~/" <> _rest, nil, _workspace), do: :error
  defp resolve_shell_prefix("./" <> rest, _home, workspace), do: {:ok, Path.join(workspace, rest)}
  defp resolve_shell_prefix(relative, _home, workspace), do: {:ok, Path.join(workspace, relative)}

  @spec shell_home([option()]) :: String.t() | nil
  defp shell_home(opts) do
    if Keyword.has_key?(opts, :home),
      do: Keyword.get(opts, :home),
      else: System.get_env("HOME")
  end

  # ── Path Extraction & Canonicalization ──────────────────────────────────────

  @doc "Extracts candidate file path arguments from a tool call argument map (including nested MCP `arguments` and path lists)."
  @spec extract_path_args(map()) :: [String.t()]
  def extract_path_args(args) when is_map(args) do
    norm_args = Map.new(args, fn {k, v} -> {to_string(k), v} end)

    direct =
      Enum.flat_map(@path_arg_keys, fn key ->
        case Map.get(norm_args, key) do
          val when is_binary(val) and val != "" -> [val]
          _other -> []
        end
      end)

    listed =
      Enum.flat_map(@path_list_keys, fn key ->
        case Map.get(norm_args, key) do
          vals when is_list(vals) -> Enum.filter(vals, &(is_binary(&1) and &1 != ""))
          _other -> []
        end
      end)

    nested_args =
      case Map.get(norm_args, "arguments") do
        inner when is_map(inner) -> extract_path_args(inner)
        _other -> []
      end

    nested_edits =
      case Map.get(norm_args, "edits") do
        edits when is_list(edits) ->
          edits |> Enum.filter(&is_map/1) |> Enum.flat_map(&extract_path_args/1)

        _other ->
          []
      end

    Enum.uniq(direct ++ listed ++ nested_args ++ nested_edits)
  end

  @spec resolve_roots([option()]) :: [String.t()]
  defp resolve_roots(opts) do
    case Keyword.get(opts, :roots) do
      roots when is_list(roots) and roots != [] ->
        Enum.filter(roots, &is_binary/1)

      _none ->
        case Keyword.get(opts, :project_root) do
          root when is_binary(root) and root != "" -> [root]
          _none -> []
        end
    end
  end

  @spec valid_path_string?(String.t()) :: boolean()
  defp valid_path_string?(""), do: false
  defp valid_path_string?(path), do: not String.contains?(path, <<0>>)

  @spec candidate_paths(String.t(), String.t() | nil) :: [String.t()]
  defp candidate_paths(path, base) do
    expanded =
      cond do
        Path.type(path) == :absolute -> Path.expand(path)
        is_binary(base) -> Path.expand(path, base)
        true -> nil
      end

    if expanded do
      left_to_right = left_to_right_canonical(path, base)
      lexical_canonical = canonical_allow_missing(expanded)
      parent_entry = parent_resolved_entry(expanded)

      [left_to_right, lexical_canonical, parent_entry, expanded]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
    else
      []
    end
  end

  @spec left_to_right_canonical(String.t(), String.t() | nil) :: String.t() | nil
  defp left_to_right_canonical(path, base) do
    case Path.type(path) do
      :absolute ->
        ["/" | parts] = Path.split(path)
        walk_components(parts, "/", 0)

      :relative when is_binary(base) ->
        canon_base = canonical_allow_missing(Path.expand(base))
        walk_components(Path.split(path), canon_base, 0)

      _other ->
        nil
    end
  end

  @spec parent_resolved_entry(String.t()) :: String.t()
  defp parent_resolved_entry(expanded) do
    case Path.basename(expanded) do
      name when name in ["", ".", ".."] ->
        canonical_allow_missing(expanded)

      name ->
        parent = canonical_allow_missing(Path.dirname(expanded))
        Path.join(parent, name)
    end
  end

  @doc false
  @spec canonical_allow_missing(String.t()) :: String.t()
  def canonical_allow_missing(path) when is_binary(path) do
    case Root.canonical_path(path, allow_missing: true) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> Path.expand(path)
    end
  end

  @spec walk_components([String.t()], String.t(), non_neg_integer()) :: String.t()
  defp walk_components(_parts, current, depth) when depth >= @max_symlink_depth, do: current
  defp walk_components([], current, _depth), do: current
  defp walk_components(["/" | rest], _current, depth), do: walk_components(rest, "/", depth)
  defp walk_components(["." | rest], current, depth), do: walk_components(rest, current, depth)

  defp walk_components([".." | rest], current, depth),
    do: walk_components(rest, Path.dirname(current), depth)

  defp walk_components([part | rest], current, depth) do
    candidate = Path.join(current, part)

    case File.lstat(candidate) do
      {:ok, %File.Stat{type: :symlink}} ->
        case File.read_link(candidate) do
          {:ok, target} ->
            resolved = Path.expand(target, current)
            ["/" | target_parts] = Path.split(resolved)
            walk_components(target_parts ++ rest, "/", depth + 1)

          {:error, _reason} ->
            Path.expand(Path.join([candidate | rest]))
        end

      {:ok, _stat} ->
        walk_components(rest, candidate, depth)

      {:error, :enoent} ->
        Path.expand(Path.join([candidate | rest]))

      {:error, _reason} ->
        Path.expand(Path.join([candidate | rest]))
    end
  end

  # ── Path Comparison Helpers ─────────────────────────────────────────────────

  @spec case_insensitive?([option()]) :: boolean()
  defp case_insensitive?(opts) do
    Keyword.get_lazy(opts, :platform, &Trust.platform/0) == :macos
  end

  @spec paths_equal?(String.t(), String.t(), boolean()) :: boolean()
  defp paths_equal?(same, same, _ci?), do: true

  defp paths_equal?(left, right, true),
    do: String.downcase(left) == String.downcase(right) or same_existing_file?(left, right)

  defp paths_equal?(left, right, false), do: same_existing_file?(left, right)

  @spec same_existing_file?(String.t(), String.t()) :: boolean()
  defp same_existing_file?(left, right) do
    case {File.stat(left), File.stat(right)} do
      {{:ok, a}, {:ok, b}} ->
        {a.major_device, a.minor_device, a.inode} == {b.major_device, b.minor_device, b.inode}

      _missing ->
        false
    end
  end

  @spec inside_or_equal?(String.t(), String.t(), boolean()) :: boolean()
  defp inside_or_equal?(path, root, ci?) do
    paths_equal?(path, root, ci?) or strictly_inside?(path, root, ci?)
  end

  @spec strictly_inside?(String.t(), String.t(), boolean()) :: boolean()
  defp strictly_inside?(path, "/", _ci?), do: path != "/"

  defp strictly_inside?(path, root, false), do: String.starts_with?(path, root <> "/")

  defp strictly_inside?(path, root, true) do
    String.starts_with?(String.downcase(path), String.downcase(root) <> "/")
  end

  @spec relative_to(String.t(), String.t(), boolean()) :: String.t()
  defp relative_to(path, "/", _ci?), do: String.trim_leading(path, "/")

  defp relative_to(path, root, false), do: Path.relative_to(path, root)

  defp relative_to(path, root, true),
    do: Path.relative_to(String.downcase(path), String.downcase(root))
end
