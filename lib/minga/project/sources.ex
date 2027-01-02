defmodule Minga.Project.Sources do
  @moduledoc """
  Everything Minga loads from one project, found and examined in one place.

  A project can carry configuration that is code: `.minga.exs` is evaluated, `.minga/mcp.json` lists programs Minga starts, and each folder in `.minga/plugins` is a plugin. It can also carry Agent instructions (`AGENTS.md`, `.minga/AGENTS.md`), skills (`.agents/skills`, `.minga/skills`), and saved shell rules (`.minga/permissions.local.toml`). `admit/2` applies the rules of `Minga.Project.Trust` to config, MCP, and plugins once and returns what may be used: the bytes of each file as they were read from the examined open file, and the canonical root of each plugin. A caller uses what it is given and never goes back to the disk with a name of its own, so what was examined is what is loaded.

  `inspect_trust/2` extends that inspection across all project-supplied files and code roots without evaluating code or starting processes, computing a deterministic SHA-256 digest and a summary of what will run or load if the user trusts the project.

  Some things a project declares are only known once its files are read: the programs behind its MCP servers. `process/5` turns such a declaration into the facts needed to start it. `Minga.Project.Trust.code_root/3` does the same for the folder an `extension ..., path:` names.
  """

  alias Minga.Project.Trust

  @config_file ".minga.exs"
  @config_folder ".minga"
  @mcp_file "mcp.json"
  @plugins_folder "plugins"
  @shell_rules_file "permissions.local.toml"
  @skipped_walk_dirs ~w(.git node_modules _build deps .expert .elixir_ls)

  @enforce_keys [:root, :user_id, :config, :mcp, :plugins]
  defstruct [:root, :user_id, :config, :mcp, :plugins]

  @typedoc "One thing a project may carry: not there, usable, or refused with the path and the reason."
  @type part(found) ::
          :absent | {:ok, found} | {:refused, path :: String.t(), Trust.code_refusal()}

  @typedoc "A configuration file: its canonical path and the bytes read from the open file that was examined."
  @type file :: %{path: String.t(), content: binary()}

  @typedoc "One plugin by its folder name: the canonical root to register, or why it is left out."
  @type plugin :: {name :: String.t(), {:ok, String.t()} | {:error, Trust.code_refusal()}}

  @typedoc "The canonical plugins folder and the plugins in it, by name."
  @type plugins :: %{folder: String.t(), plugins: [plugin()]}

  @typedoc """
  A process a project declares, as the facts needed to start it.

  `executable` is an absolute path that was examined, and `cwd` is the canonical project root. Neither can be supplied by the project's own data. `args` and `env` are passed on as declared.
  """
  @type process :: %{
          executable: String.t(),
          args: [String.t()],
          env: %{String.t() => String.t()},
          cwd: String.t()
        }

  @typedoc "Category of a trustable item supplied by a project."
  @type trust_category :: :config | :mcp | :plugins | :instructions | :skills | :shell_rules

  @typedoc "One project-supplied artifact shown in the trust prompt."
  @type trust_item :: %{
          category: trust_category(),
          title: String.t(),
          detail: String.t(),
          path: String.t(),
          refused: Trust.code_refusal() | nil
        }

  @typedoc "Complete trust inspection for a project root, without evaluating code or starting processes."
  @type trust_inspection :: %{
          sources: t(),
          digest: String.t(),
          has_content?: boolean(),
          has_extensions_or_plugins?: boolean(),
          items: [trust_item()]
        }

  @type t :: %__MODULE__{
          root: String.t(),
          user_id: Trust.user_id() | nil,
          config: part(file()),
          mcp: part(file()),
          plugins: part(plugins())
        }

  @doc """
  Examines `root` and everything Minga would load from it.

  A root that fails the rule gives a refusal, and then nothing of it is read. Otherwise each part is judged on its own: a refused file or plugin leaves the rest usable.
  """
  @spec admit(String.t()) :: {:ok, t()} | {:error, Trust.config_refusal()}
  @spec admit(String.t(), [Trust.option()]) :: {:ok, t()} | {:error, Trust.config_refusal()}
  def admit(root, opts \\ []) when is_binary(root) and is_list(opts) do
    opts = Keyword.put_new_lazy(opts, :user_id, &Trust.current_user_id/0)
    user_id = Keyword.fetch!(opts, :user_id)

    with {:ok, canonical} <- Trust.config_root(root, opts) do
      {:ok,
       %__MODULE__{
         root: canonical,
         user_id: user_id,
         config: file(Path.join(canonical, @config_file), user_id, opts),
         mcp: file_in_folder(Path.join(canonical, @config_folder), @mcp_file, user_id, opts),
         plugins: plugins(Path.join([canonical, @config_folder, @plugins_folder]), user_id, opts)
       }}
    end
  end

  @doc """
  Inspects everything a project supplies without evaluating code or starting processes, returning a deterministic SHA-256 digest and a summary of items that would load or run.
  """
  @spec inspect_trust(String.t()) :: {:ok, trust_inspection()} | {:error, Trust.config_refusal()}
  @spec inspect_trust(String.t(), [Trust.option()]) ::
          {:ok, trust_inspection()} | {:error, Trust.config_refusal()}
  def inspect_trust(root, opts \\ []) when is_binary(root) and is_list(opts) do
    opts = Keyword.put_new_lazy(opts, :user_id, &Trust.current_user_id/0)

    with {:ok, %__MODULE__{} = sources} <- admit(root, opts) do
      {config_manifest, config_items, has_ext?} = inspect_config(sources, opts)
      {mcp_manifest, mcp_items} = inspect_mcp(sources, opts)
      {plugin_manifest, plugin_items, has_plugins?} = inspect_plugins(sources, opts)
      {instruction_manifest, instruction_items} = inspect_instructions(sources, opts)
      {skill_manifest, skill_items} = inspect_skills(sources, opts)
      {rules_manifest, rules_items} = inspect_shell_rules(sources, opts)

      items =
        config_items ++
          mcp_items ++ plugin_items ++ instruction_items ++ skill_items ++ rules_items

      manifest = %{
        root: sources.root,
        config: config_manifest,
        mcp: mcp_manifest,
        plugins: plugin_manifest,
        instructions: instruction_manifest,
        skills: skill_manifest,
        shell_rules: rules_manifest
      }

      digest =
        :crypto.hash(:sha256, :erlang.term_to_binary(manifest, [:deterministic]))
        |> Base.encode16(case: :lower)

      {:ok,
       %{
         sources: sources,
         digest: digest,
         has_content?: items != [],
         has_extensions_or_plugins?: has_ext? or has_plugins?,
         items: items
       }}
    end
  end

  @doc """
  Turns a program a project declares into the facts needed to start it.

  The program is found and judged by `Minga.Project.Trust.executable/4` against the project root, and the working directory is that root. Arguments and environment values are the project's own and are passed on untouched.
  """
  @spec process(t(), String.t(), [String.t()], %{String.t() => String.t()}) ::
          {:ok, process()} | {:error, Trust.code_refusal()}
  @spec process(t(), String.t(), [String.t()], %{String.t() => String.t()}, [Trust.option()]) ::
          {:ok, process()} | {:error, Trust.code_refusal()}
  def process(%__MODULE__{root: root, user_id: user_id}, command, args, env, opts \\ [])
      when is_binary(command) and is_list(args) and is_map(env) and is_list(opts) do
    with {:ok, executable} <- Trust.executable(root, command, user_id, opts) do
      {:ok, %{executable: executable, args: args, env: env, cwd: root}}
    end
  end

  @doc "The folder names of the project's plugins, whether or not each one may be used."
  @spec plugin_names(t()) :: [String.t()]
  def plugin_names(%__MODULE__{plugins: {:ok, %{plugins: plugins}}}),
    do: Enum.map(plugins, fn {name, _root} -> name end)

  def plugin_names(%__MODULE__{}), do: []

  @spec file(String.t(), Trust.user_id() | nil, [Trust.option()]) :: part(file())
  defp file(path, user_id, opts) do
    if File.exists?(path), do: read(path, user_id, opts), else: :absent
  end

  @spec read(String.t(), Trust.user_id() | nil, [Trust.option()]) :: part(file())
  defp read(path, user_id, opts) do
    case Trust.read_config_file(path, user_id, opts) do
      {:ok, content, canonical} -> {:ok, %{path: canonical, content: content}}
      {:error, reason} -> {:refused, path, reason}
    end
  end

  # The folder is held to the rule for a folder that configuration is read from, and the file is then read by
  # its name inside the canonical folder.
  @spec file_in_folder(String.t(), String.t(), Trust.user_id() | nil, [Trust.option()]) ::
          part(file())
  defp file_in_folder(folder, name, user_id, opts) do
    path = Path.join(folder, name)

    if File.exists?(path) do
      case Trust.config_folder(folder, user_id, opts) do
        {:ok, canonical} -> read(Path.join(canonical, name), user_id, opts)
        {:error, reason} -> {:refused, path, reason}
      end
    else
      :absent
    end
  end

  # Only a folder is a plugin. A stray file in the plugins folder is passed over.
  @spec plugins(String.t(), Trust.user_id() | nil, [Trust.option()]) :: part(plugins())
  defp plugins(dir, user_id, opts) do
    if File.dir?(dir) do
      with {:ok, folder} <- Trust.config_folder(dir, user_id, opts),
           {:ok, names} <- list(folder) do
        {:ok, %{folder: folder, plugins: Enum.map(names, &plugin(folder, &1, user_id, opts))}}
      else
        {:error, reason} -> {:refused, dir, reason}
      end
    else
      :absent
    end
  end

  @spec list(String.t()) :: {:ok, [String.t()]} | {:error, Trust.code_refusal()}
  defp list(folder) do
    case File.ls(folder) do
      {:ok, names} ->
        {:ok, names |> Enum.filter(&File.dir?(Path.join(folder, &1))) |> Enum.sort()}

      {:error, reason} ->
        {:error, {:unreadable, folder, reason}}
    end
  end

  @spec plugin(String.t(), String.t(), Trust.user_id() | nil, [Trust.option()]) :: plugin()
  defp plugin(folder, name, user_id, opts),
    do: {name, Trust.code_root(Path.join(folder, name), user_id, opts)}

  # ── Trust Inspection & Hashing ──────────────────────────────────────────────

  @spec inspect_config(t(), [Trust.option()]) ::
          {term(), [trust_item()], has_extensions? :: boolean()}
  defp inspect_config(%__MODULE__{config: :absent}, _opts), do: {:absent, [], false}

  defp inspect_config(%__MODULE__{config: {:refused, path, reason}}, _opts) do
    {{:refused, reason},
     [
       %{
         category: :config,
         title: @config_file,
         detail: Trust.explain(reason, @config_file),
         path: path,
         refused: reason
       }
     ], false}
  end

  defp inspect_config(%__MODULE__{config: {:ok, %{path: path, content: content}}} = sources, opts) do
    {ext_count, path_roots} = static_extension_info(path, content)
    config_mcp_entries = static_mcp_servers(path, content)

    {hashed_ext_roots, ext_refusal} =
      Enum.map_reduce(path_roots, nil, &inspect_extension_root(&1, sources.user_id, opts, &2))

    {config_mcp_manifest, config_mcp_items} =
      Enum.map_reduce(config_mcp_entries, [], fn server, acc ->
        inspect_mcp_server(server, path, sources, opts, acc)
      end)

    has_ext? = ext_count > 0

    detail =
      case {ext_refusal, ext_count} do
        {nil, 0} -> "Elixir project config"
        {nil, 1} -> "Elixir project config (declares 1 extension)"
        {nil, n} -> "Elixir project config (declares #{n} extensions)"
        {reason, _count} -> Trust.explain(reason, @config_file)
      end

    manifest = {:ok, :crypto.hash(:sha256, content), hashed_ext_roots, config_mcp_manifest}

    item = %{
      category: :config,
      title: @config_file,
      detail: detail,
      path: path,
      refused: ext_refusal
    }

    {manifest, [item | Enum.reverse(config_mcp_items)], has_ext?}
  end

  @spec static_mcp_servers(String.t(), binary()) :: [map()]
  defp static_mcp_servers(config_path, source) do
    case Code.string_to_quoted(source, file: config_path) do
      {:ok, ast} ->
        ast
        |> Macro.prewalker()
        |> Enum.flat_map(&extract_mcp_server_literals/1)

      {:error, _reason} ->
        []
    end
  end

  @doc """
  Returns the set of inspected `{name, executable, args, sorted_env, cwd, executable_digest}` identities declared statically in `.minga.exs`.

  Used by `Minga.Config.Loader` to withhold any `.minga.exs` MCP declaration whose resolved executable, arguments, environment, or working directory does not match what the user inspected and approved.
  """
  @spec approved_config_mcp_identities(t(), [Trust.option()]) :: MapSet.t(tuple())
  def approved_config_mcp_identities(sources, opts \\ [])

  def approved_config_mcp_identities(
        %__MODULE__{config: {:ok, %{path: path, content: content}}} = sources,
        opts
      ) do
    path
    |> static_mcp_servers(content)
    |> Enum.reduce(MapSet.new(), fn server, acc ->
      {entry, _items} = inspect_mcp_server(server, path, sources, opts, [])

      case entry do
        {name, executable, args, env, cwd, exe_hash} when is_binary(executable) ->
          MapSet.put(acc, {name, executable, args, env, cwd, exe_hash})

        _refused ->
          acc
      end
    end)
  end

  def approved_config_mcp_identities(%__MODULE__{}, _opts), do: MapSet.new()

  @spec extract_mcp_server_literals(Macro.t()) :: [map()]
  defp extract_mcp_server_literals({:set, _meta, [:agent_mcp_servers, servers]})
       when is_list(servers),
       do: Enum.flat_map(servers, &literal_mcp_server_map/1)

  defp extract_mcp_server_literals({{:., _, [_recv, :set]}, _, [:agent_mcp_servers, servers]})
       when is_list(servers),
       do: Enum.flat_map(servers, &literal_mcp_server_map/1)

  defp extract_mcp_server_literals({:mcp_server, _meta, [name, opts]})
       when is_binary(name) and is_list(opts),
       do: [mcp_server_opts_map(name, opts)]

  defp extract_mcp_server_literals({{:., _, [_recv, :mcp_server]}, _, [name, opts]})
       when is_binary(name) and is_list(opts),
       do: [mcp_server_opts_map(name, opts)]

  defp extract_mcp_server_literals(_node), do: []

  @spec mcp_server_opts_map(String.t(), keyword()) :: map()
  defp mcp_server_opts_map(name, opts) do
    opts
    |> Enum.reduce(%{"name" => name}, &put_literal_mcp_field/2)
  end

  @spec literal_mcp_server_map(Macro.t()) :: [map()]
  defp literal_mcp_server_map({:%{}, _meta, pairs}) when is_list(pairs) do
    map = Enum.reduce(pairs, %{}, &put_literal_mcp_field/2)
    if map == %{}, do: [], else: [map]
  end

  defp literal_mcp_server_map(_other), do: []

  @spec put_literal_mcp_field(term(), map()) :: map()
  defp put_literal_mcp_field({k, v}, acc)
       when (is_atom(k) or is_binary(k)) and (is_binary(v) or is_number(v)),
       do: Map.put(acc, k, v)

  defp put_literal_mcp_field({k, v}, acc) when (is_atom(k) or is_binary(k)) and is_list(v) do
    if Enum.all?(v, &is_binary/1), do: Map.put(acc, k, v), else: acc
  end

  defp put_literal_mcp_field({k, {:%{}, _, env_pairs}}, acc) when is_atom(k) or is_binary(k),
    do: Map.put(acc, k, literal_string_map(env_pairs))

  defp put_literal_mcp_field(_pair, acc), do: acc

  @spec literal_string_map([term()]) :: %{String.t() => String.t()}
  defp literal_string_map(pairs) do
    Enum.reduce(pairs, %{}, fn
      {k, v}, acc when (is_atom(k) or is_binary(k)) and is_binary(v) ->
        Map.put(acc, to_string(k), v)

      _pair, acc ->
        acc
    end)
  end

  @spec inspect_extension_root(
          String.t(),
          Trust.user_id() | nil,
          [Trust.option()],
          Trust.code_refusal() | nil
        ) :: {term(), Trust.code_refusal() | nil}
  defp inspect_extension_root(ext_path, user_id, opts, refusal) do
    with {:ok, canon} <- Trust.code_root(ext_path, user_id, opts),
         {:ok, tree_hash} <- hash_code_tree(canon, user_id, opts) do
      {{:ok, ext_path, tree_hash}, refusal}
    else
      {:error, reason} -> {{:refused, ext_path, reason}, refusal || reason}
    end
  end

  @spec static_extension_info(String.t(), binary()) :: {non_neg_integer(), [String.t()]}
  defp static_extension_info(config_path, source) do
    case Code.string_to_quoted(source, file: config_path) do
      {:ok, ast} ->
        config_dir = Path.dirname(config_path)

        {count, paths} =
          ast
          |> Macro.prewalker()
          |> Enum.reduce({0, []}, fn
            {:extension, _meta, [_name, opts]}, {c, ps} when is_list(opts) ->
              {c + 1, maybe_add_ext_path(ps, opts, config_dir)}

            {:extension, _meta, [_mod]}, {c, ps} ->
              {c + 1, ps}

            {{:., _, [_recv, :extension]}, _, [_name, opts]}, {c, ps} when is_list(opts) ->
              {c + 1, maybe_add_ext_path(ps, opts, config_dir)}

            {{:., _, [_recv, :extension]}, _, [_mod]}, {c, ps} ->
              {c + 1, ps}

            _node, acc ->
              acc
          end)

        {count, Enum.uniq(Enum.reverse(paths))}

      {:error, _reason} ->
        {0, []}
    end
  end

  @spec maybe_add_ext_path([String.t()], keyword(), String.t()) :: [String.t()]
  defp maybe_add_ext_path(paths, opts, config_dir) do
    case Keyword.get(opts, :path) do
      rel when is_binary(rel) and rel != "" -> [Path.expand(rel, config_dir) | paths]
      _other -> paths
    end
  end

  @spec inspect_mcp(t(), [Trust.option()]) :: {term(), [trust_item()]}
  defp inspect_mcp(%__MODULE__{mcp: :absent}, _opts), do: {:absent, []}

  defp inspect_mcp(%__MODULE__{mcp: {:refused, path, reason}}, _opts) do
    {{:refused, reason},
     [
       %{
         category: :mcp,
         title: ".minga/mcp.json",
         detail: Trust.explain(reason, ".minga/mcp.json"),
         path: path,
         refused: reason
       }
     ]}
  end

  defp inspect_mcp(%__MODULE__{mcp: {:ok, %{path: path, content: content}}} = sources, opts) do
    entries = decode_mcp_entries(content)

    {resolved_manifest, items} =
      case entries do
        {:ok, [_ | _] = servers} ->
          Enum.map_reduce(servers, [], fn server, acc ->
            inspect_mcp_server(server, path, sources, opts, acc)
          end)

        {:ok, []} ->
          {[],
           [
             %{
               category: :mcp,
               title: ".minga/mcp.json",
               detail: "No MCP servers configured",
               path: path,
               refused: nil
             }
           ]}

        {:error, detail} ->
          {{:invalid, detail},
           [
             %{
               category: :mcp,
               title: ".minga/mcp.json",
               detail: detail,
               path: path,
               refused: nil
             }
           ]}
      end

    {{:ok, :crypto.hash(:sha256, content), resolved_manifest}, items}
  end

  @spec decode_mcp_entries(binary()) :: {:ok, [map()]} | {:error, String.t()}
  defp decode_mcp_entries(content) do
    case JSON.decode(content) do
      {:ok, %{"mcpServers" => servers}} when is_map(servers) ->
        entries =
          servers
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.flat_map(fn
            {name, cfg} when is_map(cfg) -> [Map.put(cfg, "name", name)]
            _ -> []
          end)

        {:ok, entries}

      {:ok, %{"servers" => servers}} when is_list(servers) ->
        {:ok, Enum.filter(servers, &is_map/1)}

      {:ok, servers} when is_list(servers) ->
        {:ok, Enum.filter(servers, &is_map/1)}

      {:ok, _other} ->
        {:error, "Invalid .minga/mcp.json structure"}

      {:error, _reason} ->
        {:error, "Invalid JSON in .minga/mcp.json"}
    end
  end

  @spec inspect_mcp_server(map(), String.t(), t(), [Trust.option()], [trust_item()]) ::
          {term(), [trust_item()]}
  defp inspect_mcp_server(server, mcp_path, sources, opts, items) do
    normalized = stringify_keys(server)
    raw_name = Map.get(normalized, "name", "unnamed")
    name = if is_binary(raw_name), do: raw_name, else: inspect(raw_name)

    case Map.get(normalized, "command") do
      command when is_binary(command) and command != "" ->
        args = normalize_string_list(Map.get(normalized, "args"))
        env = normalize_env_pairs(Map.get(normalized, "env"))
        build_mcp_server_entry(name, command, args, env, mcp_path, sources, opts, items)

      other ->
        reason = {:unreadable, mcp_path, {:invalid_command, other}}

        item = %{
          category: :mcp,
          title: name,
          detail: "Invalid MCP command: expected a non-empty string, got #{inspect(other)}",
          path: mcp_path,
          refused: reason
        }

        {{name, :refused, other, [], [], reason}, [item | items]}
    end
  end

  @spec stringify_keys(map()) :: map()
  defp stringify_keys(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  @spec build_mcp_server_entry(
          String.t(),
          String.t(),
          [String.t()],
          [{String.t(), String.t()}],
          String.t(),
          t(),
          [Trust.option()],
          [trust_item()]
        ) :: {term(), [trust_item()]}
  defp build_mcp_server_entry(name, command, args, env, mcp_path, sources, opts, items) do
    with {:ok, proc} <- process(sources, command, args, Map.new(env), opts),
         {:ok, exe_hash} <-
           executable_digest(proc.executable, sources.user_id, Keyword.put(opts, :root, proc.cwd)) do
      item = %{
        category: :mcp,
        title: name,
        detail: mcp_server_detail(proc, env),
        path: mcp_path,
        refused: nil
      }

      {{name, proc.executable, proc.args, env, proc.cwd, exe_hash}, [item | items]}
    else
      {:error, reason} ->
        item = %{
          category: :mcp,
          title: name,
          detail: Trust.explain(reason, command),
          path: mcp_path,
          refused: reason
        }

        {{name, :refused, command, args, env, reason}, [item | items]}
    end
  end

  @spec mcp_server_detail(process(), [{String.t(), String.t()}]) :: String.t()
  defp mcp_server_detail(proc, env) do
    cmd_line = Enum.join([proc.executable | proc.args], " ")

    env_suffix =
      case env do
        [] -> ""
        pairs -> ", env: " <> Enum.map_join(pairs, ", ", &elem(&1, 0))
      end

    "#{cmd_line} (cwd: #{Path.basename(proc.cwd)}#{env_suffix})"
  end

  @spec normalize_string_list(term()) :: [String.t()]
  defp normalize_string_list(list) when is_list(list),
    do: Enum.filter(list, &is_binary/1)

  defp normalize_string_list(_other), do: []

  @spec normalize_env_pairs(term()) :: [{String.t(), String.t()}]
  defp normalize_env_pairs(env) when is_map(env) do
    env
    |> Enum.filter(fn {_k, v} -> is_binary(v) end)
    |> Enum.map(fn {k, v} -> {to_string(k), v} end)
    |> Enum.sort()
  end

  defp normalize_env_pairs(_other), do: []

  @doc """
  Returns `{:ok, sha256}` for a file-backed executable (hashed in bounded 64 KiB chunks), `{:ok, nil}` only for bare command names without `/`, or `{:error, reason}` when a file-backed path cannot be verified.

  Pass `:root` in `opts` to match `Trust.executable/4` policy (project-local executables must be owned and closed to others; external system executables outside `:root` only need to be readable regular files).
  """
  @spec executable_digest(String.t(), Trust.user_id() | nil, keyword()) ::
          {:ok, binary() | nil} | {:error, Trust.code_refusal()}
  def executable_digest(executable, user_id, opts \\ []) when is_binary(executable) do
    if String.contains?(executable, "/") do
      case Trust.hash_executable_file(executable, user_id, opts) do
        {:ok, digest, _canon} -> {:ok, digest}
        {:error, reason} -> {:error, reason}
      end
    else
      {:ok, nil}
    end
  end

  @spec inspect_plugins(t(), [Trust.option()]) ::
          {term(), [trust_item()], has_plugins? :: boolean()}
  defp inspect_plugins(%__MODULE__{plugins: :absent}, _opts), do: {:absent, [], false}

  defp inspect_plugins(%__MODULE__{plugins: {:refused, path, reason}}, _opts) do
    {{:refused, reason},
     [
       %{
         category: :plugins,
         title: ".minga/plugins",
         detail: Trust.explain(reason, ".minga/plugins"),
         path: path,
         refused: reason
       }
     ], false}
  end

  defp inspect_plugins(
         %__MODULE__{plugins: {:ok, %{plugins: plugins}}} = sources,
         opts
       ) do
    {manifest_entries, items} =
      Enum.map_reduce(plugins, [], fn
        {name, {:ok, canon_root}}, acc ->
          case hash_code_tree(canon_root, sources.user_id, opts) do
            {:ok, tree_hash} ->
              item = %{
                category: :plugins,
                title: name,
                detail: Path.relative_to(canon_root, sources.root),
                path: canon_root,
                refused: nil
              }

              {{name, {:ok, canon_root, tree_hash}}, [item | acc]}

            {:error, reason} ->
              item = %{
                category: :plugins,
                title: name,
                detail: Trust.explain(reason, name),
                path: canon_root,
                refused: reason
              }

              {{name, {:refused, reason}}, [item | acc]}
          end

        {name, {:error, reason}}, acc ->
          item = %{
            category: :plugins,
            title: name,
            detail: Trust.explain(reason, name),
            path: Path.join([sources.root, @config_folder, @plugins_folder, name]),
            refused: reason
          }

          {{name, {:refused, reason}}, [item | acc]}
      end)

    {manifest_entries, Enum.reverse(items), plugins != []}
  end

  @spec inspect_instructions(t(), [Trust.option()]) :: {term(), [trust_item()]}
  defp inspect_instructions(%__MODULE__{root: root, user_id: user_id}, opts) do
    paths = discover_agents_md_paths(root)

    {manifest, items} =
      Enum.reduce(paths, {[], []}, fn path, {m_acc, i_acc} ->
        rel = Path.relative_to(path, root)

        case Trust.read_config_file(path, user_id, opts) do
          {:ok, "", _canon} ->
            {m_acc, i_acc}

          {:ok, content, canon} ->
            hash = :crypto.hash(:sha256, content)

            item = %{
              category: :instructions,
              title: rel,
              detail: "Agent instructions (#{byte_size(content)} bytes)",
              path: canon,
              refused: nil
            }

            {[{rel, {:ok, hash}} | m_acc], [item | i_acc]}

          {:error, reason} ->
            item = %{
              category: :instructions,
              title: rel,
              detail: Trust.explain(reason, rel),
              path: path,
              refused: reason
            }

            {[{rel, {:refused, reason}} | m_acc], [item | i_acc]}
        end
      end)

    {Enum.reverse(manifest), Enum.reverse(items)}
  end

  @doc """
  Returns true when `dir` is strictly inside `root` (at a path segment boundary) and every intermediate directory can be inspected for `AGENTS.md` without crossing skipped directories, `CACHEDIR.TAG` directories, or symlinks.
  """
  @spec instruction_dir_allowed?(String.t(), String.t()) :: boolean()
  def instruction_dir_allowed?(root, dir) when is_binary(root) and is_binary(dir) do
    root_parts = Path.split(root)
    dir_parts = Path.split(dir)

    case strip_prefix_parts(dir_parts, root_parts) do
      {:ok, relative_segments} ->
        not File.exists?(Path.join(root, "CACHEDIR.TAG")) and
          instruction_segments_allowed?(root, relative_segments)

      :error ->
        false
    end
  end

  @spec strip_prefix_parts([String.t()], [String.t()]) :: {:ok, [String.t()]} | :error
  defp strip_prefix_parts(rest, []), do: {:ok, rest}

  defp strip_prefix_parts([seg | dir_rest], [seg | root_rest]),
    do: strip_prefix_parts(dir_rest, root_rest)

  defp strip_prefix_parts(_dir_parts, _root_parts), do: :error

  @spec instruction_segments_allowed?(String.t(), [String.t()]) :: boolean()
  defp instruction_segments_allowed?(_current, []), do: true

  defp instruction_segments_allowed?(_current, [seg | _rest]) when seg in @skipped_walk_dirs,
    do: false

  defp instruction_segments_allowed?(current, [seg | rest]) do
    next = Path.join(current, seg)

    case File.lstat(next) do
      {:ok, %File.Stat{type: :directory}} ->
        not File.exists?(Path.join(next, "CACHEDIR.TAG")) and
          instruction_segments_allowed?(next, rest)

      _other ->
        false
    end
  end

  @spec discover_agents_md_paths(String.t()) :: [String.t()]
  defp discover_agents_md_paths(root) do
    minga_agents = Path.join([root, @config_folder, "AGENTS.md"])
    extra = if File.exists?(minga_agents), do: [minga_agents], else: []

    case File.stat(root) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        visited = MapSet.new([dir_identity(stat)])
        {found, _visited} = scan_agents_md_dir(root, visited, [])
        (found ++ extra) |> Enum.uniq() |> Enum.sort()

      _other ->
        Enum.sort(extra)
    end
  end

  @spec scan_agents_md_dir(String.t(), MapSet.t(tuple()), [String.t()]) ::
          {[String.t()], MapSet.t(tuple())}
  defp scan_agents_md_dir(dir, visited, acc) do
    case File.ls(dir) do
      {:ok, entries} -> scan_agents_md_entries(dir, entries, visited, acc)
      {:error, _reason} -> {acc, visited}
    end
  end

  @spec scan_agents_md_entries(String.t(), [String.t()], MapSet.t(tuple()), [String.t()]) ::
          {[String.t()], MapSet.t(tuple())}
  defp scan_agents_md_entries(dir, entries, visited, acc) do
    if "CACHEDIR.TAG" in entries do
      {acc, visited}
    else
      entries
      |> Enum.sort()
      |> Enum.reduce({acc, visited}, fn entry, {a, v} ->
        descend_agents_md_entry(dir, entry, v, a)
      end)
    end
  end

  @spec descend_agents_md_entry(String.t(), String.t(), MapSet.t(tuple()), [String.t()]) ::
          {[String.t()], MapSet.t(tuple())}
  defp descend_agents_md_entry(_dir, entry, visited, acc) when entry in @skipped_walk_dirs,
    do: {acc, visited}

  defp descend_agents_md_entry(dir, "AGENTS.md", visited, acc) do
    {[Path.join(dir, "AGENTS.md") | acc], visited}
  end

  defp descend_agents_md_entry(dir, entry, visited, acc) do
    path = Path.join(dir, entry)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        id = dir_identity(stat)

        if MapSet.member?(visited, id),
          do: {acc, visited},
          else: scan_agents_md_dir(path, MapSet.put(visited, id), acc)

      _other ->
        {acc, visited}
    end
  end

  @spec dir_identity(File.Stat.t()) :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp dir_identity(%File.Stat{major_device: maj, minor_device: min, inode: inode}),
    do: {maj, min, inode}

  @spec inspect_skills(t(), [Trust.option()]) :: {term(), [trust_item()]}
  defp inspect_skills(%__MODULE__{root: root, user_id: user_id}, opts) do
    rel_dirs = [".agents/skills", ".minga/skills"]

    {manifest, items} =
      Enum.reduce(rel_dirs, {[], []}, fn rel_dir, {m_acc, i_acc} ->
        dir = Path.join(root, rel_dir)
        inspect_skill_dir(root, rel_dir, dir, user_id, opts, m_acc, i_acc)
      end)

    {Enum.reverse(manifest), Enum.reverse(items)}
  end

  @spec inspect_skill_dir(
          String.t(),
          String.t(),
          String.t(),
          Trust.user_id() | nil,
          [Trust.option()],
          [term()],
          [trust_item()]
        ) :: {[term()], [trust_item()]}
  defp inspect_skill_dir(root, rel_dir, dir, user_id, opts, m_acc, i_acc) do
    if File.dir?(dir) do
      inspect_existing_skill_dir(root, rel_dir, dir, user_id, opts, m_acc, i_acc)
    else
      {m_acc, i_acc}
    end
  end

  @spec inspect_existing_skill_dir(
          String.t(),
          String.t(),
          String.t(),
          Trust.user_id() | nil,
          [Trust.option()],
          [term()],
          [trust_item()]
        ) :: {[term()], [trust_item()]}
  defp inspect_existing_skill_dir(root, rel_dir, dir, user_id, opts, m_acc, i_acc) do
    with {:ok, canon_dir} <- Trust.code_root(dir, user_id, opts),
         {:ok, tree_hash} <- hash_code_tree(canon_dir, user_id, opts) do
      entries = discover_skill_entries(canon_dir)

      new_items =
        Enum.map(entries, fn {skill_name, skill_file} ->
          %{
            category: :skills,
            title: "#{rel_dir}/#{skill_name}",
            detail: "Agent skill",
            path: skill_file,
            refused: nil
          }
        end)

      {[{rel_dir, {:ok, tree_hash}} | m_acc], Enum.reverse(new_items) ++ i_acc}
    else
      {:error, {:too_many_entries, canon_dir, _limit} = reason} ->
        refused_skill_dir(rel_dir, canon_dir, reason, m_acc, i_acc)

      {:error, reason} ->
        refused_skill_dir(rel_dir, Path.join(root, rel_dir), reason, m_acc, i_acc)
    end
  end

  @spec refused_skill_dir(String.t(), String.t(), Trust.code_refusal(), [term()], [trust_item()]) ::
          {[term()], [trust_item()]}
  defp refused_skill_dir(rel_dir, path, reason, m_acc, i_acc) do
    item = %{
      category: :skills,
      title: rel_dir,
      detail: Trust.explain(reason, rel_dir),
      path: path,
      refused: reason
    }

    {[{rel_dir, {:refused, reason}} | m_acc], [item | i_acc]}
  end

  @spec discover_skill_entries(String.t()) :: [{String.t(), String.t()}]
  defp discover_skill_entries(canon_dir) do
    case File.ls(canon_dir) do
      {:ok, names} -> skill_entries_from_names(canon_dir, names)
      {:error, _reason} -> []
    end
  end

  @spec skill_entries_from_names(String.t(), [String.t()]) :: [{String.t(), String.t()}]
  defp skill_entries_from_names(canon_dir, names) do
    names
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      skill_dir = Path.join(canon_dir, name)
      skill_file = Path.join(skill_dir, "SKILL.md")

      if match?({:ok, %File.Stat{type: :directory}}, File.lstat(skill_dir)) and
           match?({:ok, %File.Stat{type: :regular}}, File.lstat(skill_file)) do
        [{name, skill_file}]
      else
        []
      end
    end)
  end

  @spec inspect_shell_rules(t(), [Trust.option()]) :: {term(), [trust_item()]}
  defp inspect_shell_rules(%__MODULE__{root: root, user_id: user_id}, opts) do
    folder = Path.join(root, @config_folder)

    case file_in_folder(folder, @shell_rules_file, user_id, opts) do
      :absent ->
        {:absent, []}

      {:ok, %{path: path, content: content}} ->
        item = %{
          category: :shell_rules,
          title: ".minga/#{@shell_rules_file}",
          detail: "Saved project shell trust rules",
          path: path,
          refused: nil
        }

        {{:ok, :crypto.hash(:sha256, content)}, [item]}

      {:refused, path, reason} ->
        item = %{
          category: :shell_rules,
          title: ".minga/#{@shell_rules_file}",
          detail: Trust.explain(reason, ".minga/#{@shell_rules_file}"),
          path: path,
          refused: reason
        }

        {{:refused, reason}, [item]}
    end
  end

  @spec hash_code_tree(String.t(), Trust.user_id() | nil, [Trust.option()]) ::
          {:ok, binary()} | {:error, {:too_many_entries, String.t(), pos_integer()}}
  defp hash_code_tree(canon_root, user_id, opts) do
    limit = Keyword.get(opts, :entry_limit, Trust.code_entry_limit())

    case collect_code_entries(canon_root, canon_root, user_id, opts, limit, []) do
      {:ok, entries, _left} ->
        digest =
          entries
          |> Enum.sort()
          |> :erlang.term_to_binary([:deterministic])
          |> then(&:crypto.hash(:sha256, &1))

        {:ok, digest}

      :truncated ->
        {:error, {:too_many_entries, canon_root, limit}}
    end
  end

  @spec collect_code_entries(
          String.t(),
          String.t(),
          Trust.user_id() | nil,
          [Trust.option()],
          non_neg_integer(),
          [term()]
        ) :: {:ok, [term()], non_neg_integer()} | :truncated
  defp collect_code_entries(root, dir, user_id, opts, left, acc) do
    case File.ls(dir) do
      {:ok, names} -> collect_code_dir_names(root, dir, names, user_id, opts, left, acc)
      {:error, reason} -> {:ok, [{Path.relative_to(dir, root), :ls_error, reason} | acc], left}
    end
  end

  @spec collect_code_dir_names(
          String.t(),
          String.t(),
          [String.t()],
          Trust.user_id() | nil,
          [Trust.option()],
          non_neg_integer(),
          [term()]
        ) :: {:ok, [term()], non_neg_integer()} | :truncated
  defp collect_code_dir_names(_root, _dir, [], _user_id, _opts, left, acc),
    do: {:ok, acc, left}

  defp collect_code_dir_names(root, dir, names, user_id, opts, left, acc) do
    names
    |> Enum.sort()
    |> Enum.reduce_while({:ok, acc, left}, fn
      _name, {:ok, _a, 0} ->
        {:halt, :truncated}

      name, {:ok, a, l} ->
        path = Path.join(dir, name)
        rel = Path.relative_to(path, root)

        case collect_one_code_entry(root, path, rel, user_id, opts, l - 1, a) do
          {:ok, next_acc, next_left} -> {:cont, {:ok, next_acc, next_left}}
          :truncated -> {:halt, :truncated}
        end
    end)
  end

  @spec collect_one_code_entry(
          String.t(),
          String.t(),
          String.t(),
          Trust.user_id() | nil,
          [Trust.option()],
          non_neg_integer(),
          [term()]
        ) :: {:ok, [term()], non_neg_integer()} | :truncated
  defp collect_one_code_entry(root, path, rel, user_id, opts, left, acc) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        collect_code_entries(root, path, user_id, opts, left, [{rel, :dir} | acc])

      {:ok, %File.Stat{type: :regular}} ->
        digest =
          case Trust.read_config_file(path, user_id, opts) do
            {:ok, bytes, _canon} -> {:ok, :crypto.hash(:sha256, bytes)}
            {:error, reason} -> {:error, reason}
          end

        {:ok, [{rel, :regular, digest} | acc], left}

      {:ok, %File.Stat{type: :symlink}} ->
        target = File.read_link(path)
        {:ok, [{rel, :symlink, target} | acc], left}

      {:ok, %File.Stat{type: type}} ->
        {:ok, [{rel, :other, type} | acc], left}

      {:error, reason} ->
        {:ok, [{rel, :stat_error, reason} | acc], left}
    end
  end
end
