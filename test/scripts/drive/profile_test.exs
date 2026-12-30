Code.require_file("../../../scripts/drive/load.exs", __DIR__)

defmodule Drive.ProfileTest do
  # The checkout fixtures use real git worktrees and the virtualenv checks executable access.
  use ExUnit.Case, async: false

  alias Drive.Profile
  import Bitwise, only: [band: 2]

  @moduletag timeout: 30_000

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga-drive-profile-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    {physical_path, 0} = System.cmd("/bin/pwd", ["-P"], cd: dir)
    base = String.trim_trailing(physical_path, "\n")
    home = Path.join(base, "home")
    terminal_home = Path.join(base, "terminal-home")
    root = Path.join(base, "checkout")
    workspace = Path.join(base, "workspace")
    Enum.each([home, terminal_home, root], &File.mkdir!/1)

    options = [
      env: %{"HOME" => terminal_home, "PATH" => "/terminal/bin"},
      account: fn -> {home, "/bin/zsh"} end,
      session_variable: fn _ -> nil end,
      runtime_folders: fn ^root -> ["/runtime/erlang/bin", "/runtime/elixir/bin"] end
    ]

    %{
      base: base,
      home: home,
      terminal_home: terminal_home,
      root: root,
      workspace: workspace,
      options: options
    }
  end

  test "resolves actual worktrees by path, branch, and whole ticket numbers", %{
    base: base,
    root: root
  } do
    git!(root, ["init", "-q", "-b", "main"])

    git!(root, [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@example.com",
      "-c",
      "commit.gpgsign=false",
      "-c",
      "core.hooksPath=/dev/null",
      "commit",
      "--no-verify",
      "-q",
      "--allow-empty",
      "-m",
      "start"
    ])

    trees = Path.join(base, "trees")
    one = worktree!(root, trees, "feat-drive-checkout-4741", "feat/drive-checkout-4741")
    bigger = worktree!(root, trees, "feat-ticket-47410", "feat/ticket-47410")
    folder_only = worktree!(root, trees, "fix folder only-12", "fix/renamed-branch")
    first_99 = worktree!(root, trees, "feat-one-99", "feat/one-99")
    second_99 = worktree!(root, trees, "fix-two-99", "fix/two-99")
    detached = worktree!(root, first_99, "detached", nil)
    gone = worktree!(root, trees, "gone-555", "gone-555")
    File.rm_rf!(gone)
    alias_path = link!(base, "worktree alias", second_99)

    assert Profile.resolve_checkout(nil, root) == root
    assert Profile.resolve_checkout(Path.join(root, "scripts"), root) == root
    assert Profile.resolve_checkout(second_99, root) == second_99
    assert Profile.resolve_checkout(Path.join(alias_path, "lib/deep/file.ex"), root) == second_99
    assert Profile.resolve_checkout(Path.join(detached, "lib/missing.ex"), root) == detached
    assert Profile.resolve_checkout("feat/one-99", root) == first_99
    assert Profile.resolve_checkout("main", root) == root
    assert Profile.resolve_checkout(" 4741 ", root) == one
    assert Profile.resolve_checkout("#4741", root) == one
    assert Profile.resolve_checkout("47410", root) == bigger
    assert Profile.resolve_checkout("12", root) == folder_only

    error = assert_raise ArgumentError, fn -> Profile.resolve_checkout("99", root) end
    assert error.message =~ "matches 2 worktrees"
    assert error.message =~ first_99
    assert error.message =~ second_99
    refute error.message =~ one

    for spec <- ["feat/missing", "31337", "555", second_99 <> "not-a-worktree"] do
      error = assert_raise ArgumentError, fn -> Profile.resolve_checkout(spec, root) end
      assert error.message =~ "matches no worktree"
      assert error.message =~ "#{root} (main)"
      assert error.message =~ "#{detached} (detached HEAD)"
      refute error.message =~ gone
    end

    for spec <- ["", "  ", 4741] do
      assert_raise ArgumentError, ~r/"checkout" is a path inside a worktree/, fn ->
        Profile.resolve_checkout(spec, root)
      end
    end
  end

  test "an unbuilt checkout gets shell-safe build instructions for that checkout", %{base: base} do
    root = Path.join(base, "owner's checkout")
    bundle = Path.join(root, "macos/DerivedData/Build/Products/Debug/Minga.app")

    error = assert_raise ArgumentError, fn -> Profile.check_built!(root) end
    assert error.message =~ "the debug app is not built: #{bundle}"
    assert error.message =~ "cd '#{base}/owner'\"'\"'s checkout' && mix protocol.gen && "
    assert error.message =~ "make xcodegen-generate native.support && mix swift.build"
    assert error.message =~ "-destination platform=macOS,arch="
    assert error.message =~ "build && mix compile"

    write!(bundle, "Contents/MacOS/Minga", "binary")
    assert Profile.check_built!(root) == :ok
  end

  test "the default profile is private and only passes allowed host keys", ctx do
    write!(ctx.home, ".config/minga/config.exs", "owner config")
    write!(ctx.home, ".local/share/minga/extensions/notes/lib.ex", "owner extension")

    options =
      Keyword.update!(
        ctx.options,
        :env,
        &Map.merge(&1, %{
          "MIX_HOME" => "/shared/mix",
          "XDG_CONFIG_HOME" => "/owner/config",
          "TMPDIR" => "/owner/tmp",
          "MIX_ENV" => "prod",
          "MINGA_READ_LOGIN_SHELL_PATH" => "1",
          "MINGA_DEV_REAL_HOME" => "1",
          "MINGA_DRIVE_AGENT_SCRIPT" => "/owner/agent.json",
          "SHELL" => "/not/the/login/shell",
          "OPENAI_API_KEY" => "secret"
        })
      )

    prepared = Profile.prepare!(ctx.root, ctx.workspace, %{}, options)
    profile = Path.join(ctx.workspace, "profile")
    env = prepared.env

    assert env["PATH"] == "/terminal/bin"
    assert env["MIX_HOME"] == "/shared/mix"
    assert env["HEX_HOME"] == Path.join(ctx.terminal_home, ".hex")
    assert env["GOCACHE"] == Path.join(ctx.terminal_home, "Library/Caches/go-build")
    assert env["MIX_ENV"] == "dev"
    assert env["MINGA_DEV_PROFILE"] == profile
    assert env["MINGA_DRIVER_SOCKET"] == Path.join(ctx.workspace, "driver.sock")
    assert env["MINGA_DRIVER_PROJECT_DIRECTORY"] == Path.join(ctx.workspace, "project")

    for {key, name} <- [
          {"HOME", "home"},
          {"XDG_CONFIG_HOME", "config"},
          {"XDG_DATA_HOME", "data"},
          {"XDG_CACHE_HOME", "cache"},
          {"XDG_STATE_HOME", "state"},
          {"TMPDIR", "tmp"}
        ] do
      assert env[key] == Path.join(profile, name)
      assert band(File.stat!(env[key]).mode, 0o777) == 0o700
    end

    assert band(File.stat!(profile).mode, 0o777) == 0o700

    assert Map.take(
             env,
             ~w(OPENAI_API_KEY SHELL MINGA_READ_LOGIN_SHELL_PATH MINGA_DEV_REAL_HOME MINGA_DRIVE_AGENT_SCRIPT)
           ) == %{}

    refute File.exists?(Path.join(env["XDG_CONFIG_HOME"], "minga/config.exs"))
    refute File.exists?(Path.join(env["XDG_DATA_HOME"], "minga/extensions"))
  end

  test "project copies use checkout-relative and literal absolute sources, not caller or home paths",
       ctx do
    write!(ctx.root, "fixture.txt", "from this checkout")
    write!(ctx.root, "fixture/value.txt", "fixture value")
    write!(ctx.root, "fixture/tool.sh", "#!/bin/sh\n") |> File.chmod!(0o755)
    write!(ctx.root, "~/fixture.txt", "literal tilde")
    write!(ctx.terminal_home, "fixture.txt", "not the tilde fixture")
    external = write!(ctx.base, "outside/value.txt", "outside the checkout")
    File.mkdir!(Path.join(ctx.base, "outside/deep"))
    link!(ctx.root, "fixture/jump", Path.join(ctx.base, "outside/deep"))
    link!(ctx.root, "fixture/symlink.txt", external)
    link!(ctx.root, "fixture/dir-link", Path.join(ctx.base, "outside"))
    File.mkdir!(ctx.workspace)

    prepared =
      Profile.prepare!(
        ctx.root,
        ctx.workspace,
        %{
          "copy" => %{
            "fixture.txt" => "fixture.txt",
            "nested" => "fixture",
            "absolute.txt" => external,
            "through-link.txt" => "fixture/jump/../value.txt",
            "~" => "~/fixture.txt"
          },
          "files" => %{
            "nested/value.txt" => "inline override",
            "new/deep/file.ex" => "inline file"
          },
          "open" => "nested/value.txt"
        },
        ctx.options
      )

    assert prepared.opened == Path.join(prepared.project, "nested/value.txt")
    assert File.read!(prepared.opened) == "inline override"
    assert File.read!(Path.join(prepared.project, "fixture.txt")) == "from this checkout"
    assert File.read!(Path.join(prepared.project, "~")) == "literal tilde"
    assert File.read!(Path.join(prepared.project, "new/deep/file.ex")) == "inline file"

    for name <- [
          "absolute.txt",
          "through-link.txt",
          "nested/symlink.txt",
          "nested/dir-link/value.txt"
        ] do
      path = Path.join(prepared.project, name)
      assert File.read!(path) == "outside the checkout"
      assert File.lstat!(path).type == :regular
    end

    assert File.lstat!(Path.join(prepared.project, "nested/dir-link")).type == :directory
    assert band(File.stat!(Path.join(prepared.project, "nested/tool.sh")).mode, 0o777) == 0o755
    File.write!(Path.join(prepared.project, "nested/symlink.txt"), "instance's change")
    assert File.read!(external) == "outside the checkout"
    assert File.read!(Path.join(ctx.root, "fixture/value.txt")) == "fixture value"
  end

  test "project destinations reject traversal, and an open must name a copied file", ctx do
    for path <- ["", "/absolute", "../escape", "sub/../escape", "contained\0extra"],
        launch <- [
          %{"files" => %{path => "text"}},
          %{"copy" => %{path => "fixture"}},
          %{"open" => path}
        ] do
      assert_raise ArgumentError, ~r/not a path inside the project/, fn ->
        Profile.check_launch!(launch)
      end
    end

    assert_raise ArgumentError,
                 ~r/open names "missing.txt", which the project copy does not have/,
                 fn ->
                   Profile.prepare!(
                     ctx.root,
                     ctx.workspace,
                     %{"open" => "missing.txt"},
                     ctx.options
                   )
                 end

    assert_raise ArgumentError,
                 ~r/open names "folder", which the project copy does not have/,
                 fn ->
                   Profile.prepare!(
                     ctx.root,
                     ctx.workspace <> "-directory",
                     %{
                       "files" => %{"folder/file" => "content"},
                       "open" => "folder"
                     },
                     ctx.options
                   )
                 end
  end

  test "launch fields must have the expected shapes" do
    for {launch, error} <- [
          {%{"checkout" => "main"}, ~r/unknown fields.*checkout/},
          {%{"copy" => ["source"]}, ~r/"copy" maps project paths to strings/},
          {%{"files" => %{"file" => 3}}, ~r/"files" maps project paths to strings/},
          {%{"open" => false}, ~r/"open" is a project path/},
          {%{"width" => 900}, ~r/give width and height together/},
          {%{"width" => 900, "height" => true}, ~r/"height" is a number of points/},
          {%{"config" => [false]}, ~r/"config" is a list of config.exs lines/},
          {%{"agent" => %{}}, ~r/"agent" is a list of turns or the path/},
          {%{"realConfig" => "yes"}, ~r/"realConfig" is true or false/},
          {%{"dockEnvironment" => "yes"}, ~r/"dockEnvironment" is true or false/}
        ] do
      assert_raise ArgumentError, error, fn -> Profile.check_launch!(launch) end
    end
  end

  test "keeps inline and checkout- or home-relative stand-in scripts outside the project", ctx do
    inline = [%{"reply" => "inline"}]
    relative = [%{"reply" => "from the checkout"}]
    home = [%{"reply" => "from the terminal home"}]
    write!(ctx.root, "turns.json", JSON.encode!(relative))
    write!(ctx.terminal_home, "turns.json", JSON.encode!(home))

    for {{agent, turns}, index} <-
          Enum.with_index([{inline, inline}, {"turns.json", relative}, {"~/turns.json", home}]) do
      workspace = ctx.workspace <> "-#{index}"

      prepared =
        Profile.prepare!(
          ctx.root,
          workspace,
          %{
            "agent" => agent,
            "config" => ["set :lsp_auto_start, false"]
          },
          ctx.options
        )

      script = Path.join(workspace, "agent.json")
      assert prepared.env["MINGA_DRIVE_AGENT_SCRIPT"] == script
      assert script |> File.read!() |> JSON.decode!() == turns
      refute File.exists?(Path.join(prepared.project, "agent.json"))
      assert prepared.opened == nil

      assert File.read!(Path.join(prepared.env["XDG_CONFIG_HOME"], "minga/config.exs")) ==
               "use Minga.Config\n\nset :agent_model, \"minga-drive:stand-in\"\nset :lsp_auto_start, false\n"
    end

    write!(ctx.root, "bad.json", "not JSON")

    assert_raise ArgumentError, ~r/invalid agent JSON.*bad.json/, fn ->
      Profile.prepare!(ctx.root, ctx.workspace, %{"agent" => "bad.json"}, ctx.options)
    end
  end

  test "real config copies only editor setup, handles links, and never edits owner files", ctx do
    config = Path.join(ctx.home, ".config/minga")
    data = Path.join(ctx.home, ".local/share/minga")
    dotfiles = Path.join(ctx.base, "dotfiles")
    original_config = "use Minga.Config\n\nset :theme, :dotfiles\n"
    hook = "#!/bin/sh\necho owner hook\n"
    write!(dotfiles, "config.exs", original_config) |> File.chmod!(0o755)
    write!(dotfiles, "hook.sh", hook) |> File.chmod!(0o755)
    write!(dotfiles, "gui_settings.exs", "owner GUI settings")
    write!(config, "oauth.json", "rotating token")
    write!(config, "credentials.json", "static credentials")
    write!(config, "minga.log", "owner log")
    write!(config, "agent/sessions/session-1.json", "{}")
    write!(config, "agent/sessions/.remote_tokens/session-1.json", "remote token")

    for name <- ~w(config.exs hook.sh gui_settings.exs),
        do: link!(config, name, Path.join(dotfiles, name))

    link!(config, "oauth-alias", "oauth.json")

    link!(
      config,
      "remote-alias",
      Path.join(config, "agent/sessions/.remote_tokens/session-1.json")
    )

    link!(config, "logs-alias", Path.join(config, "minga.log"))
    link!(dotfiles, "inner/back", dotfiles)
    write!(data, "events.db", "owner history")
    write!(data, "extensions/notes/lib.ex", "defmodule Notes do\nend\n")
    write!(data, "extensions/notes/data/history.log", "extension log")
    link!(data, "extensions/notes/data/shared", "../../../../../../../dotfiles")
    link!(data, "extensions/notes/data/gone", Path.join(ctx.base, "missing"))
    write!(data, "tools/pyright/pyright", "#!/bin/sh\n")
    link!(data, "tools/bin/pyright", "../pyright/pyright")
    originals = snapshot([ctx.home, dotfiles])

    options =
      Keyword.put(ctx.options, :session_variable, fn
        "XDG_CONFIG_HOME" -> "relative-not-an-xdg-root"
        _ -> nil
      end)

    %{env: env} =
      Profile.prepare!(
        ctx.root,
        ctx.workspace,
        %{
          "realConfig" => true,
          "config" => ["set :lsp_auto_start, false"]
        },
        options
      )

    copy_config = Path.join(env["XDG_CONFIG_HOME"], "minga")
    copy_data = Path.join(env["XDG_DATA_HOME"], "minga")
    assert env["HOME"] == ctx.home
    assert env["MINGA_DEV_REAL_HOME"] == "1"
    assert env["PATH"] == "/terminal/bin"
    refute Map.has_key?(env, "MINGA_READ_LOGIN_SHELL_PATH")
    assert env["XDG_CONFIG_HOME"] == Path.join(ctx.workspace, "profile/config")

    assert File.read!(Path.join(copy_config, "config.exs")) ==
             original_config <>
               "\n# Added by minga-drive for this instance.\nset :lsp_auto_start, false\n"

    for name <- ~w(config.exs hook.sh gui_settings.exs) do
      assert File.lstat!(Path.join(copy_config, name)).type == :regular
    end

    assert File.read!(Path.join(copy_config, "hook.sh")) == hook
    assert band(File.stat!(Path.join(copy_config, "hook.sh")).mode, 0o777) == 0o755
    assert File.read!(Path.join(copy_config, "credentials.json")) == "static credentials"
    assert File.read!(Path.join(copy_config, "agent/sessions/session-1.json")) == "{}"

    for name <-
          ~w(oauth.json oauth-alias remote-alias minga.log logs-alias agent/sessions/.remote_tokens) do
      assert File.lstat(Path.join(copy_config, name)) == {:error, :enoent}
    end

    notes = Path.join(copy_data, "extensions/notes")
    assert File.read!(Path.join(notes, "lib.ex")) == "defmodule Notes do\nend\n"
    assert File.lstat!(Path.join(notes, "data/shared")).type == :directory
    assert File.read!(Path.join(notes, "data/shared/gui_settings.exs")) == "owner GUI settings"
    assert File.dir?(Path.join(notes, "data/shared/inner"))
    assert File.lstat(Path.join(notes, "data/shared/inner/back")) == {:error, :enoent}
    assert File.lstat(Path.join(notes, "data/gone")) == {:error, :enoent}
    assert File.lstat(Path.join(notes, "data/history.log")) == {:error, :enoent}
    refute File.exists?(Path.join(copy_data, "events.db"))
    assert File.read_link!(Path.join(copy_data, "tools/bin/pyright")) == "../pyright/pyright"

    File.write!(Path.join(copy_config, "gui_settings.exs"), "instance GUI settings")
    File.write!(Path.join(copy_config, "config.exs"), "instance settings", [:append])
    File.write!(Path.join(copy_data, "tools/bin/pyright"), "instance tool")
    assert snapshot([ctx.home, dotfiles]) == originals
  end

  test "Dock environment uses the launchd path or fallback and does not copy config on its own",
       ctx do
    write!(ctx.home, ".config/minga/config.exs", "owner config")
    session_path = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/session"

    for {path, index} <- Enum.with_index([session_path, nil]) do
      options = Keyword.put(ctx.options, :session_variable, fn "PATH" -> path end)

      %{env: env} =
        Profile.prepare!(
          ctx.root,
          ctx.workspace <> "-#{index}",
          %{"dockEnvironment" => true},
          options
        )

      assert env["PATH"] ==
               "/runtime/erlang/bin:/runtime/elixir/bin:" <>
                 (path || "/usr/bin:/bin:/usr/sbin:/sbin")

      assert env["SHELL"] == "/bin/zsh"
      assert env["MINGA_READ_LOGIN_SHELL_PATH"] == "1"
      assert env["MINGA_DEV_REAL_HOME"] == "1"
      assert env["HOME"] == ctx.home
      refute File.exists?(Path.join(env["XDG_CONFIG_HOME"], "minga/config.exs"))
    end
  end

  test "tools and virtualenvs relocate through both named and resolved XDG roots", ctx do
    real_data = Path.join(ctx.base, "real data")
    File.mkdir!(real_data)
    data_alias = link!(ctx.base, "XDG data alias", real_data)
    config = Path.join(ctx.base, "session config")
    write!(config, "minga/config.exs", "from the launchd config root")
    data = Path.join(real_data, "minga")
    tools = Path.join(data, "tools")
    alias_tools = Path.join(data_alias, "minga/tools")
    prettier = "prettier/node_modules/.bin/prettier"
    write!(tools, "prettier/node_modules/prettier/bin/prettier.cjs", "require('../index.js')\n")
    link!(tools, prettier, "../prettier/bin/prettier.cjs")
    link!(tools, "bin/prettier", Path.join(alias_tools, prettier))
    python = write!(ctx.base, "python/bin/python3", "#!/bin/sh\n")
    File.chmod!(python, 0o755)
    venv = Path.join(tools, "black/venv")
    named_venv = Path.join(alias_tools, "black/venv")
    cfg = "home = #{Path.dirname(python)}\ncommand = #{python} -m venv #{named_venv}\n"
    entry = "#!#{venv}/bin/python3\n# toolchain: #{data}/toolchains/xcodegen\n"
    write!(venv, "pyvenv.cfg", cfg)
    write!(venv, "bin/black", entry) |> File.chmod!(0o755)
    write!(venv, "bin/binary", <<0>> <> venv)
    write!(venv, "bin/unrelated", tools <> "-backup/bin/black")
    link!(venv, "bin/python3", python)
    link!(tools, "bin/black", Path.join(venv, "bin/black"))
    write!(data, "toolchains/xcodegen/xcodegen", "toolchain")
    originals = snapshot([real_data, config])

    options =
      Keyword.put(ctx.options, :session_variable, fn
        "XDG_CONFIG_HOME" -> config
        "XDG_DATA_HOME" -> data_alias
      end)

    %{env: env} = Profile.prepare!(ctx.root, ctx.workspace, %{"realConfig" => true}, options)
    copy_data = Path.join(env["XDG_DATA_HOME"], "minga")
    copy_tools = Path.join(copy_data, "tools")
    copy_venv = Path.join(copy_tools, "black/venv")
    copy_black = Path.join(copy_venv, "bin/black")

    assert File.read!(Path.join(env["XDG_CONFIG_HOME"], "minga/config.exs")) ==
             "from the launchd config root"

    assert File.read_link!(Path.join(copy_tools, "bin/prettier")) ==
             Path.join(copy_tools, prettier)

    assert File.read!(Path.join(copy_tools, "bin/prettier")) == "require('../index.js')\n"
    assert File.read_link!(Path.join(copy_tools, "bin/black")) == copy_black

    assert File.read!(copy_black) ==
             "#!#{copy_venv}/bin/python3\n# toolchain: #{copy_data}/toolchains/xcodegen\n"

    assert band(File.stat!(copy_black).mode, 0o777) == 0o755
    assert File.read_link!(Path.join(copy_venv, "bin/python3")) == python

    assert File.read!(Path.join(copy_venv, "pyvenv.cfg")) ==
             "home = #{Path.dirname(python)}\ncommand = #{python} -m venv #{copy_venv}\n"

    assert File.read!(Path.join(copy_venv, "bin/binary")) == <<0>> <> venv
    assert File.read!(Path.join(copy_venv, "bin/unrelated")) == tools <> "-backup/bin/black"
    assert snapshot([real_data, config]) == originals
  end

  test "adding config lines does not write through a retained interpreter link", ctx do
    config = Path.join(ctx.home, ".config/minga")
    venv = Path.join(ctx.home, ".local/share/minga/tools/shell/venv")
    original = "use Minga.Config\n"
    interpreter = write!(ctx.base, "interpreter/bin/python3", original)
    File.chmod!(interpreter, 0o755)
    write!(venv, "pyvenv.cfg", "")
    link!(venv, "bin/python3", interpreter)
    link!(config, "config.exs", Path.join(venv, "bin/python3"))

    %{env: env} =
      Profile.prepare!(
        ctx.root,
        ctx.workspace,
        %{
          "realConfig" => true,
          "config" => ["set :lsp_auto_start, false"]
        },
        ctx.options
      )

    copied_config = Path.join(env["XDG_CONFIG_HOME"], "minga/config.exs")

    assert File.read!(copied_config) ==
             original <>
               "\n# Added by minga-drive for this instance.\nset :lsp_auto_start, false\n"

    assert File.read!(interpreter) == original
  end

  defp worktree!(root, parent, name, branch) do
    path = Path.join(parent, name)
    args = if branch, do: ["-b", branch, path], else: ["--detach", path]
    git!(root, ["-c", "core.hooksPath=/dev/null", "worktree", "add", "-q" | args])
    path
  end

  defp git!(root, args) do
    {output, status} =
      System.cmd("git", args,
        cd: root,
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    assert status == 0, "git #{Enum.join(args, " ")}: #{output}"
  end

  defp write!(root, relative, bytes) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
    path
  end

  defp link!(root, relative, target) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.ln_s!(target, path)
    path
  end

  defp snapshot(roots), do: Map.new(Enum.flat_map(roots, &snapshot_entries/1))

  defp snapshot_entries(path) do
    case File.lstat!(path).type do
      :symlink ->
        [{path, {:link, File.read_link!(path)}}]

      :regular ->
        [{path, {:file, File.read!(path)}}]

      :directory ->
        [
          {path, :directory}
          | Enum.flat_map(File.ls!(path), &snapshot_entries(Path.join(path, &1)))
        ]
    end
  end
end
