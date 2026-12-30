defmodule Drive.Profile do
  @moduledoc "Checkout selection and private filesystem/environment setup for driven launches."

  import Bitwise, only: [band: 2]

  @inherited ~w(PATH USER LOGNAME LANG LC_ALL LC_CTYPE TZ DEVELOPER_DIR SDKROOT
                ASDF_DATA_DIR MISE_DATA_DIR MISE_CONFIG_DIR MIX_HOME MIX_ARCHIVES HEX_HOME
                REBAR_CACHE_DIR ELIXIR_MAKE_CACHE_DIR GOCACHE GOMODCACHE GOPATH GOROOT
                GOTOOLCHAIN ZIG_GLOBAL_CACHE_DIR ERL_FLAGS)
  @home_defaults %{
    "ASDF_DATA_DIR" => ".asdf",
    "MIX_HOME" => ".mix",
    "HEX_HOME" => ".hex",
    "GOPATH" => "go",
    "MISE_DATA_DIR" => ".local/share/mise",
    "MISE_CONFIG_DIR" => ".config/mise",
    "GOCACHE" => "Library/Caches/go-build",
    "ELIXIR_MAKE_CACHE_DIR" => "Library/Caches/elixir_make"
  }
  @profile_dirs %{
    "HOME" => "home",
    "XDG_CONFIG_HOME" => "config",
    "XDG_DATA_HOME" => "data",
    "XDG_CACHE_HOME" => "cache",
    "XDG_STATE_HOME" => "state",
    "TMPDIR" => "tmp"
  }
  @session_path "/usr/bin:/bin:/usr/sbin:/sbin"
  @real_data_folders ~w(extensions extension_cache hex_extension_installs grammars tools toolchains)
  @excluded_config ~w(oauth.json agent/sessions/.remote_tokens)
  @launch_fields ~w(action agent config copy dockEnvironment files height open realConfig width)
  @app_path "macos/DerivedData/Build/Products/Debug/Minga.app"

  @typep env :: %{String.t() => String.t()}
  @typep setup_option ::
           {:env, env()}
           | {:account, (-> {Path.t(), String.t()})}
           | {:session_variable, (String.t() -> String.t() | nil)}
           | {:runtime_folders, (Path.t() -> [Path.t()])}
  @type prepared :: %{
          env: env(),
          project: Path.t(),
          opened: Path.t() | nil,
          socket_path: Path.t()
        }

  @spec resolve_checkout(String.t() | nil, Path.t()) :: Path.t()
  def resolve_checkout(nil, root), do: resolve_path(root)

  def resolve_checkout(spec, root) when is_binary(spec) do
    spec = String.trim(spec)
    if spec == "", do: invalid_checkout!()
    trees = worktrees(root)

    matches =
      if String.starts_with?(spec, ["/", "~"]) do
        place = spec |> expand_home() |> resolve_path()

        trees
        |> Enum.filter(fn {path, _branch} -> within?(place, path) end)
        |> Enum.max_by(fn {path, _branch} -> byte_size(path) end, fn -> nil end)
        |> List.wrap()
      else
        branch_matches = Enum.filter(trees, fn {_path, branch} -> branch == spec end)

        if branch_matches == [] and Regex.match?(~r/\A#?\d+\z/u, spec) do
          number = String.trim_leading(spec, "#")
          pattern = Regex.compile!("(?<!\\d)#{number}(?!\\d)", "u")

          Enum.filter(trees, fn {path, branch} ->
            Regex.match?(pattern, Path.basename(path)) or Regex.match?(pattern, branch || "")
          end)
        else
          branch_matches
        end
      end

    case matches do
      [{path, _branch}] ->
        path

      [] ->
        raise ArgumentError,
              "checkout #{inspect(spec)} matches no worktree; give a path inside one, " <>
                "a branch name or a ticket number. The worktrees:\n#{list_worktrees(trees)}"

      [_ | _] ->
        raise ArgumentError,
              "checkout #{inspect(spec)} matches #{length(matches)} worktrees; " <>
                "name one by path or branch:\n#{list_worktrees(matches)}"
    end
  end

  def resolve_checkout(_spec, _root), do: invalid_checkout!()

  defp invalid_checkout! do
    raise ArgumentError,
          "launch: \"checkout\" is a path inside a worktree, a branch name or a ticket number"
  end

  defp worktrees(root) do
    {output, status} =
      System.cmd("git", ["-C", root, "worktree", "list", "--porcelain", "-z"],
        stderr_to_stdout: true
      )

    if status != 0 do
      raise ArgumentError, "git worktree list failed in #{root}: #{String.trim(output)}"
    end

    for block <- :binary.split(output, <<0, 0>>, [:global]),
        fields = :binary.split(block, <<0>>, [:global]),
        <<"worktree ", path::binary>> <- fields,
        "bare" not in fields,
        File.dir?(path) do
      branch =
        Enum.find_value(fields, fn
          <<"branch refs/heads/", branch::binary>> -> branch
          _ -> nil
        end)

      {resolve_path(path), branch}
    end
  end

  defp list_worktrees(trees) do
    Enum.map_join(trees, "\n", fn {path, branch} -> "  #{path} (#{branch || "detached HEAD"})" end)
  end

  @spec build!(Path.t(), (String.t(), [String.t()] -> :ok | {:error, binary()})) :: :ok
  def build!(root, run_step) do
    Enum.each(build_steps(), fn [command | args] = step ->
      description = Enum.map_join(step, " ", &shell_quote/1)
      IO.puts(:stderr, "minga-drive: (#{root}) #{description}")

      case run_step.(command, args) do
        :ok ->
          :ok

        {:error, output} ->
          IO.binwrite(:stderr, output)
          raise ArgumentError, "build step failed in #{root}: #{description}"
      end
    end)
  end

  @spec check_built!(Path.t()) :: :ok
  def check_built!(root) do
    app = Path.join(root, @app_path)

    unless File.exists?(Path.join(app, "Contents/MacOS/Minga")) do
      steps =
        Enum.map_join(
          build_steps(),
          " && ",
          &Enum.map_join(&1, " ", fn arg -> shell_quote(arg) end)
        )

      raise ArgumentError,
            "the debug app is not built: #{app}. Build it with: cd #{shell_quote(root)} && #{steps}"
    end

    :ok
  end

  defp build_steps do
    {arch, 0} = System.cmd("uname", ["-m"])

    [
      ["mix", "protocol.gen"],
      ["make", "xcodegen-generate", "native.support"],
      [
        "mix",
        "swift.build",
        "--",
        "-project",
        "macos/Minga.xcodeproj",
        "-scheme",
        "Minga",
        "-configuration",
        "Debug",
        "-derivedDataPath",
        "macos/DerivedData",
        "-destination",
        "platform=macOS,arch=#{String.trim(arch)}",
        "build"
      ],
      ["mix", "compile"]
    ]
  end

  defp shell_quote(word) do
    if Regex.match?(~r/\A[a-zA-Z0-9_@%+=:,\.\/-]+\z/, word) do
      word
    else
      "'" <> String.replace(word, "'", "'\"'\"'") <> "'"
    end
  end

  @spec check_launch!(map()) :: :ok
  def check_launch!(launch) when is_map(launch) do
    unknown = Map.keys(launch) -- @launch_fields

    if unknown != [] do
      raise ArgumentError,
            "launch: unknown fields #{inspect(Enum.sort(unknown))}; it takes #{inspect(@launch_fields -- ["action"])}"
    end

    for key <- ~w(copy files) do
      entries = Map.get(launch, key, %{})

      unless is_map(entries) and
               Enum.all?(entries, fn {k, v} -> is_binary(k) and is_binary(v) end) do
        raise ArgumentError, "launch: \"#{key}\" maps project paths to strings"
      end

      Enum.each(Map.keys(entries), &check_project_path!/1)
    end

    case Map.fetch(launch, "open") do
      {:ok, path} when is_binary(path) -> check_project_path!(path)
      {:ok, _} -> raise ArgumentError, "launch: \"open\" is a project path"
      :error -> :ok
    end

    if Map.has_key?(launch, "width") != Map.has_key?(launch, "height") do
      raise ArgumentError, "launch: give width and height together"
    end

    for {key, value} <- Map.take(launch, ~w(width height)), not is_number(value) do
      raise ArgumentError, "launch: \"#{key}\" is a number of points"
    end

    config = Map.get(launch, "config", [])

    unless is_list(config) and Enum.all?(config, &is_binary/1) do
      raise ArgumentError, "launch: \"config\" is a list of config.exs lines"
    end

    case Map.fetch(launch, "agent") do
      {:ok, turns} when not is_list(turns) and not is_binary(turns) ->
        raise ArgumentError,
              "launch: \"agent\" is a list of turns or the path of a JSON file holding one"

      _ ->
        :ok
    end

    for {key, value} <- Map.take(launch, ~w(realConfig dockEnvironment)), not is_boolean(value) do
      raise ArgumentError, "launch: \"#{key}\" is true or false"
    end

    :ok
  end

  def check_launch!(_launch), do: raise(ArgumentError, "launch: expected an object")

  defp check_project_path!(path) do
    # Project paths do not expand ~; it can be an ordinary filename.
    if path == "" or Path.type(path) != :relative or ".." in Path.split(path) or
         :binary.match(path, <<0>>) != :nomatch do
      raise ArgumentError, "launch: #{inspect(path)} is not a path inside the project"
    end
  end

  @spec instance_env(Path.t(), Path.t()) :: env()
  def instance_env(profile, socket_path), do: instance_env(profile, socket_path, System.get_env())

  defp instance_env(profile, socket_path, host) do
    home = Map.get_lazy(host, "HOME", &System.user_home!/0)
    env = Map.take(host, @inherited)

    env =
      Enum.reduce(@home_defaults, env, fn {key, relative}, acc ->
        Map.put_new_lazy(acc, key, fn -> Path.join(home, relative) end)
      end)

    private_directory!(profile)

    Enum.reduce(@profile_dirs, env, fn {key, name}, acc ->
      Map.put(acc, key, private_directory!(Path.join(profile, name)))
    end)
    |> Map.merge(%{
      "MIX_ENV" => "dev",
      "MINGA_DEV_PROFILE" => profile,
      "MINGA_SKIP_NATIVE_LAUNCH_BUILD" => "1",
      "MINGA_DRIVER_SOCKET" => socket_path
    })
  end

  @spec prepare!(Path.t(), Path.t(), map()) :: prepared()
  @spec prepare!(Path.t(), Path.t(), map(), [setup_option()]) :: prepared()
  def prepare!(root, workspace, launch, options \\ []) do
    check_launch!(launch)
    root = Path.absname(root)
    workspace = Path.absname(workspace)
    project = Path.join(workspace, "project")
    socket_path = Path.join(workspace, "driver.sock")
    File.mkdir_p!(workspace)
    File.mkdir!(project)
    real_project = resolve_path(project)

    Enum.each(Map.get(launch, "copy", %{}), fn {dest, source} ->
      origin = Path.absname(source, root)
      target = inside!(real_project, dest)
      File.mkdir_p!(Path.dirname(target))

      case File.stat!(origin, time: :posix) do
        %File.Stat{type: :directory} = stat -> copy_project_folder!(origin, target, stat, [])
        %File.Stat{type: :regular} -> File.copy!(origin, target)
        _ -> raise File.Error, action: "copy", path: origin, reason: :einval
      end
    end)

    Enum.each(Map.get(launch, "files", %{}), fn {dest, text} ->
      target = inside!(real_project, dest)
      File.mkdir_p!(Path.dirname(target))
      File.write!(target, text)
    end)

    opened =
      if path = launch["open"] do
        resolved = inside!(real_project, path)

        unless File.regular?(resolved) do
          raise ArgumentError,
                "launch: open names #{inspect(path)}, which the project copy does not have"
        end

        resolved
      end

    host = Keyword.get_lazy(options, :env, &System.get_env/0)

    env =
      workspace
      |> Path.join("profile")
      |> instance_env(socket_path, host)
      |> Map.put("MINGA_DRIVER_PROJECT_DIRECTORY", project)
      |> use_real_setup(launch, root, options)
      |> write_launch_config!(launch, root, workspace, host["HOME"])

    %{env: env, project: project, opened: opened, socket_path: socket_path}
  end

  defp inside!(project, path) do
    target = Path.join(project, path)
    resolved = resolve_path(target)

    unless within?(resolved, project),
      do: raise(ArgumentError, "launch: #{target} leaves the project copy")

    resolved
  end

  # Project sources follow symlinks, like copytree(..., symlinks=False). A source
  # is not constrained to the checkout. Its destination always is.
  defp copy_project_folder!(source, target, stat, chain) do
    source = resolve_path(source)

    if source in chain do
      raise ArgumentError, "launch: directory link loops back to #{source}"
    end

    File.mkdir_p!(target)
    chain = [source | chain]

    for name <- File.ls!(source) do
      origin = Path.join(source, name)
      copy = Path.join(target, name)

      case File.stat!(origin, time: :posix) do
        %File.Stat{type: :directory} = info -> copy_project_folder!(origin, copy, info, chain)
        %File.Stat{type: :regular} = info -> copy_file!(origin, copy, info)
        _ -> raise File.Error, action: "copy", path: origin, reason: :einval
      end
    end

    copy_metadata!(stat, target)
  end

  defp write_launch_config!(env, launch, root, workspace, home) do
    lines = Map.get(launch, "config", [])

    {env, lines} =
      case Map.fetch(launch, "agent") do
        {:ok, turns} ->
          script = Path.join(workspace, "agent.json")
          File.write!(script, JSON.encode!(agent_turns(turns, root, home)))

          {Map.put(env, "MINGA_DRIVE_AGENT_SCRIPT", script),
           [~s(set :agent_model, "minga-drive:stand-in") | lines]}

        :error ->
          {env, lines}
      end

    if lines != [] do
      folder = Path.join(env["XDG_CONFIG_HOME"], "minga")
      File.mkdir_p!(folder)
      File.chmod!(folder, 0o700)
      config = Path.join(folder, "config.exs")
      lines = Enum.intersperse(lines, "\n")

      if File.regular?(config) do
        # A tool's interpreter link may intentionally lead outside the profile.
        # Do not write through it even if the owner's config aliases that link.
        resolved = resolve_path(config)

        unless within?(resolved, resolve_path(env["MINGA_DEV_PROFILE"])) do
          File.rm!(config)
          copy_file!(resolved, config, File.stat!(resolved, time: :posix))
        end

        File.write!(config, ["\n# Added by minga-drive for this instance.\n", lines, "\n"], [
          :append
        ])
      else
        File.write!(config, ["use Minga.Config\n\n", lines, "\n"])
      end
    end

    env
  end

  defp agent_turns(turns, _root, _home) when is_list(turns), do: turns

  defp agent_turns(path, root, home) do
    path = path |> expand_home(home) |> Path.absname(root)

    case path |> File.read!() |> JSON.decode() do
      {:ok, turns} ->
        turns

      {:error, reason} ->
        raise ArgumentError, "launch: invalid agent JSON in #{path}: #{inspect(reason)}"
    end
  end

  defp private_directory!(path) do
    File.mkdir_p!(path)
    File.chmod!(path, 0o700)
    path
  end

  defp use_real_setup(env, launch, root, options) do
    real_config? = launch["realConfig"] == true
    dock_environment? = launch["dockEnvironment"] == true

    if real_config? or dock_environment? do
      account = Keyword.get(options, :account, &account/0)
      session_variable = Keyword.get(options, :session_variable, &session_variable/1)
      {home, shell} = account.()
      env = Map.merge(env, %{"HOME" => home, "MINGA_DEV_REAL_HOME" => "1"})
      if real_config?, do: copy_real_profile!(env, home, session_variable)

      if dock_environment? do
        runtime_folders = Keyword.get(options, :runtime_folders, &runtime_folders/1)

        path =
          Enum.join(runtime_folders.(root) ++ [session_variable.("PATH") || @session_path], ":")

        Map.merge(env, %{
          "PATH" => path,
          "SHELL" => shell,
          "MINGA_READ_LOGIN_SHELL_PATH" => "1"
        })
      else
        env
      end
    else
      env
    end
  end

  defp account do
    {uid, 0} = System.cmd("/usr/bin/id", ["-ru"])
    account_record!("uid", String.trim(uid))
  end

  defp account_record!(key, value) do
    result =
      case :os.type() do
        {:unix, :darwin} ->
          with {output, 0} <- System.cmd("/usr/bin/dscacheutil", ["-q", "user", "-a", key, value]) do
            for line <- String.split(output, "\n"), into: %{} do
              case String.split(line, ": ", parts: 2) do
                [field, entry] -> {field, entry}
                _ -> {line, nil}
              end
            end
          end

        _ ->
          with {output, 0} <- System.cmd("getent", ["passwd", value]),
               [_, _, _, _, _, home, shell] <- String.split(String.trim_trailing(output), ":") do
            %{"dir" => home, "shell" => shell}
          end
      end

    case result do
      %{"dir" => home, "shell" => shell} -> {home, shell}
      _ -> raise ArgumentError, "launch: could not find the account for #{key} #{inspect(value)}"
    end
  end

  defp session_variable(name) do
    case capture_command("launchctl", ["getenv", name], 10_000) do
      {output, 0} ->
        case String.trim(output) do
          "" -> nil
          value -> value
        end

      _ ->
        nil
    end
  end

  defp runtime_folders(root) do
    program =
      "IO.puts(\"minga-drive runtime: \" <> JSON.encode!([" <>
        "Path.join(:code.root_dir(), \"bin\"), Path.expand(\"../../bin\", :code.lib_dir(:elixir))]))"

    case capture_command("elixir", ["-e", program], 60_000, cd: root) do
      {output, 0} ->
        folders =
          Enum.find_value(String.split(output, "\n"), fn
            <<"minga-drive runtime: ", json::binary>> -> JSON.decode!(json)
            _ -> nil
          end)

        case folders do
          [_, _] -> folders
          nil -> runtime_error!(root, output)
        end

      {:error, reason} ->
        runtime_error!(root, reason)

      {output, _status} ->
        runtime_error!(root, output)
    end
  end

  defp runtime_error!(root, detail) do
    raise ArgumentError,
          "launch: could not find the Erlang and Elixir that run #{root}: #{tail(String.trim(detail), 500)}"
  end

  defp capture_command(command, arguments, timeout, options \\ []) do
    case System.find_executable(command) do
      nil ->
        {:error, "#{command} was not found on PATH"}

      executable ->
        port_options =
          [:binary, :exit_status, :stderr_to_stdout, :hide, args: arguments] ++ options

        port = Port.open({:spawn_executable, executable}, port_options)
        deadline = System.monotonic_time(:millisecond) + timeout
        capture_output(port, deadline, [])
    end
  rescue
    error in ErlangError -> {:error, Exception.message(error)}
  end

  defp capture_output(port, deadline, chunks) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      stop_command(port)
    else
      receive do
        {^port, {:data, chunk}} -> capture_output(port, deadline, [chunk | chunks])
        {^port, {:exit_status, status}} -> {IO.iodata_to_binary(Enum.reverse(chunks)), status}
      after
        remaining -> stop_command(port)
      end
    end
  end

  defp stop_command(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        System.cmd("/bin/kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)

      nil ->
        :ok
    end

    {:error, "command timed out"}
  end

  defp tail(binary, limit) when byte_size(binary) <= limit, do: binary
  defp tail(binary, limit), do: binary_part(binary, byte_size(binary) - limit, limit)

  defp copy_real_profile!(env, home, session_variable) do
    config = real_folder(home, session_variable.("XDG_CONFIG_HOME"), ".config")
    data = real_folder(home, session_variable.("XDG_DATA_HOME"), ".local/share")

    folders =
      [{config, Path.join(env["XDG_CONFIG_HOME"], "minga"), @excluded_config}] ++
        for name <- @real_data_folders do
          {Path.join(data, name), Path.join([env["XDG_DATA_HOME"], "minga", name]), []}
        end

    folders =
      for {source, copy, excluded} <- folders,
          File.dir?(source),
          do: {source, resolve_path(source), copy, excluded}

    # The same real folder may also be referred to by its unresolved path.
    roots =
      for {source, real, copy, excluded} <- folders,
          path <- Enum.uniq([source, real]),
          do: {path, copy, excluded}

    for {_source, real, copy, excluded} <- folders do
      copy_isolated!(real, copy, roots, excluded, "", [])
    end

    moves =
      roots
      |> Enum.map(fn {original, copy, _excluded} -> {original, copy} end)
      |> Enum.sort_by(fn {original, _copy} -> -byte_size(original) end)
      |> Enum.map(fn {original, copy} ->
        {Regex.compile!(Regex.escape(original) <> "(?=[/\\s'\":]|$)", "m"), copy}
      end)

    for {_source, _real, copy, _excluded} <- folders, do: rewrite_venvs!(copy, moves)
  end

  defp real_folder(home, value, default) do
    base = if value && Path.type(value) == :absolute, do: value, else: Path.join(home, default)
    Path.join(base, "minga")
  end

  defp copy_isolated!(source, target, roots, excluded, place, chain) do
    unless source in chain do
      private_directory!(target)
      chain = [source | chain]

      for name <- File.ls!(source) do
        inner = Path.join(place, name)

        unless excluded_path?(inner, excluded) do
          origin = Path.join(source, name)
          copy = Path.join(target, name)

          case File.lstat!(origin, time: :posix) do
            %File.Stat{type: :directory} ->
              copy_isolated!(origin, copy, roots, excluded, inner, chain)

            %File.Stat{type: :regular} = stat ->
              copy_file!(origin, copy, stat)

            %File.Stat{type: :symlink} ->
              copy_isolated_link!(origin, copy, roots, excluded, inner, chain)

            # The owner's profile can contain live sockets and other special files.
            _ ->
              :ok
          end
        end
      end
    end
  end

  defp copy_isolated_link!(origin, copy, roots, excluded, place, chain) do
    case File.stat(origin, time: :posix) do
      {:ok, stat} when stat.type in [:regular, :directory] ->
        link = File.read_link!(origin)
        destination = Path.absname(link, Path.dirname(origin))
        resolved = resolve_path(destination)

        # Preserve a link to another link when possible, e.g. tools/bin/prettier
        # goes through node_modules/.bin/prettier rather than skipping it.
        named = if simple_link?(link), do: normalize(destination), else: resolved
        moved = moved_target(named, roots)
        real_move = moved_target(resolved, roots)

        cond do
          moved == :excluded or real_move == :excluded or String.ends_with?(resolved, ".log") ->
            :ok

          relative_inside?(link, Path.dirname(place)) ->
            File.ln_s!(link, copy)

          moved != nil or real_move != nil ->
            File.ln_s!(moved || real_move, copy)

          venv_interpreter?(origin, resolved, stat) ->
            File.ln_s!(resolved, copy)

          stat.type == :directory ->
            copy_isolated!(resolved, copy, roots, excluded, place, chain)

          stat.type == :regular ->
            copy_file!(resolved, copy, stat)
        end

      {:ok, _special} ->
        :ok

      {:error, reason} when reason in [:enoent, :enotdir, :eloop] ->
        :ok

      {:error, reason} ->
        raise File.Error, action: "inspect isolated link", path: origin, reason: reason
    end
  end

  # After the first named component, .. would be interpreted after following
  # any intervening symlink; these paths are handled by their resolved target.
  defp simple_link?(link) do
    parts = Enum.drop_while(Path.split(link), &(&1 in ["/", ".", ".."]))
    ".." not in parts
  end

  defp relative_inside?(link, folder) do
    if Path.type(link) == :relative do
      {prefix, tail} = Enum.split_while(Path.split(link), &(&1 in [".", ".."]))
      depth = if folder == ".", do: 0, else: length(Path.split(folder))
      ".." not in tail and Enum.count(prefix, &(&1 == "..")) <= depth
    else
      false
    end
  end

  defp moved_target(path, roots) do
    Enum.find_value(roots, fn {original, copy, excluded} ->
      if within?(path, original) do
        relative = Path.relative_to(path, original)
        if excluded_path?(relative, excluded), do: :excluded, else: Path.join(copy, relative)
      end
    end)
  end

  defp excluded_path?(path, excluded) do
    Enum.any?(excluded, &within?(path, &1)) or
      Enum.any?(Path.split(path), &String.ends_with?(&1, ".log"))
  end

  defp venv_interpreter?(link, resolved, %File.Stat{type: :regular, mode: mode}) do
    bin = Path.dirname(link)
    config = Path.join(Path.dirname(bin), "pyvenv.cfg")

    Path.basename(bin) == "bin" and band(mode, 0o111) != 0 and
      match?({:ok, %File.Stat{type: :regular}}, File.lstat(config)) and
      match?({_, 0}, System.cmd("/bin/test", ["-x", resolved]))
  end

  defp venv_interpreter?(_link, _resolved, _stat), do: false

  defp rewrite_venvs!(folder, moves) do
    Enum.each(File.ls!(folder), fn name ->
      path = Path.join(folder, name)

      case File.lstat!(path) do
        %File.Stat{type: :directory} ->
          rewrite_venvs!(path, moves)

        %File.Stat{type: :regular} = stat when name == "pyvenv.cfg" ->
          rewrite_venv_file!(path, stat, moves)
          bin = Path.join(folder, "bin")

          if File.dir?(bin) do
            Enum.each(File.ls!(bin), fn script ->
              script = Path.join(bin, script)
              rewrite_venv_file!(script, File.lstat!(script), moves)
            end)
          end

        _ ->
          :ok
      end
    end)
  end

  defp rewrite_venv_file!(path, %File.Stat{type: :regular, size: size}, moves)
       when size <= 1_048_576 do
    data = File.read!(path)

    if :binary.match(data, <<0>>, scope: {0, min(byte_size(data), 8192)}) == :nomatch do
      changed =
        Enum.reduce(moves, data, fn {pattern, copy}, bytes ->
          Regex.replace(pattern, bytes, fn _ -> copy end)
        end)

      if changed != data, do: File.write!(path, changed)
    end
  end

  defp rewrite_venv_file!(_path, _stat, _moves), do: :ok

  defp copy_file!(source, target, stat) do
    File.copy!(source, target)
    copy_metadata!(stat, target)
  end

  defp copy_metadata!(stat, target) do
    # File.Stat defaults omitted fields to nil. OTP requires :undefined to leave ownership alone.
    File.write_stat!(target, %{stat | uid: :undefined, gid: :undefined, ctime: :undefined},
      time: :posix
    )
  end

  defp within?(path, root),
    do: path == root or String.starts_with?(path, String.trim_trailing(root, "/") <> "/")

  defp expand_home(path, home \\ nil)

  defp expand_home("~" <> rest, home) do
    [user | suffix] = String.split(rest, "/", parts: 2)

    home =
      if user == "", do: home || System.user_home!(), else: elem(account_record!("name", user), 0)

    if suffix == [], do: home, else: Path.join(home, hd(suffix))
  end

  defp expand_home(path, _home), do: path

  defp normalize(path) do
    path
    |> Path.split()
    |> Enum.reduce("/", fn
      "/", _acc -> "/"
      ".", acc -> acc
      "..", acc -> Path.dirname(acc)
      part, acc -> Path.join(acc, part)
    end)
  end

  # Path.expand/1 collapses .. before reading symlinks. Resolve components in
  # filesystem order, even if the path has a suffix that does not yet exist.
  defp resolve_path(path), do: resolve_components(Path.split(Path.absname(path)), "/", 0)

  defp resolve_components([], parent, _hops), do: parent
  defp resolve_components(["/" | rest], _parent, hops), do: resolve_components(rest, "/", hops)
  defp resolve_components(["." | rest], parent, hops), do: resolve_components(rest, parent, hops)

  defp resolve_components([".." | rest], parent, hops),
    do: resolve_components(rest, Path.dirname(parent), hops)

  defp resolve_components([name | rest], parent, hops) do
    path = Path.join(parent, name)

    case File.read_link(path) do
      {:ok, link} when hops < 40 ->
        resolve_components(Path.split(link) ++ rest, parent, hops + 1)

      {:ok, _link} ->
        raise File.Error, action: "resolve path", path: path, reason: :eloop

      {:error, reason} when reason in [:einval, :enoent, :enotdir] ->
        resolve_components(rest, path, hops)

      {:error, reason} ->
        raise File.Error, action: "resolve path", path: path, reason: reason
    end
  end
end
