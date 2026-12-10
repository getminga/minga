defmodule Minga.LoginShellPathTest do
  # Not async: some tests start real processes (stand-in shells, never the user's).
  # Those can hit the BEAM child-process race.
  use ExUnit.Case, async: false

  alias Minga.LoginShellPath

  @launchd_path "/usr/bin:/bin:/usr/sbin:/sbin"

  # A command backend that plays a fixed list of events and reports each stop to the test.
  defmodule ScriptedCommand do
    @behaviour Minga.ExternalCommand

    @impl true
    def start(executable, args, opts) do
      send(Keyword.fetch!(opts, :test), {:started, executable, args, Keyword.get(opts, :env)})
      {:ok, %{events: Keyword.fetch!(opts, :events), test: Keyword.fetch!(opts, :test)}}
    end

    @impl true
    def next(%{events: []} = handle, _wait_ms), do: {:timeout, handle}

    def next(%{events: [event | rest]} = handle, _wait_ms) do
      handle = %{handle | events: rest}

      case event do
        {:data, data} -> {:data, data, handle}
        {:exit_status, status} -> {:exit_status, status, handle}
      end
    end

    @impl true
    def stop(%{test: test}) do
      send(test, :stopped)
      :ok
    end
  end

  setup do
    tmp = Path.join(System.tmp_dir!(), "minga-login-shell-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp: tmp}
  end

  describe "resolve/2 without the launcher's request" do
    test "keeps the path and starts nothing, as for a terminal launch, mix or a test" do
      env = %{"PATH" => @launchd_path, "SHELL" => "/bin/zsh"}
      opts = [command_backend: {ScriptedCommand, test: self(), events: []}]

      assert LoginShellPath.resolve(env, opts) == :unchanged

      assert LoginShellPath.resolve(Map.put(env, "MINGA_READ_LOGIN_SHELL_PATH", "0"), opts) ==
               :unchanged

      refute_received {:started, _shell, _args, _env}
    end
  end

  describe "resolve/2 for an app launch" do
    test "uses the shell's folders first and keeps the folders Minga started with", %{tmp: tmp} do
      shell = stand_in_shell(tmp, "zsh", "exit 0")

      events = [
        {:data, "Welcome back!\nMARK/Users/alice/.local/bin:/opt/home"},
        {:data, "brew/bin:/usr/bin:/binMARK"},
        {:data, "Saving session...\n"},
        {:exit_status, 0}
      ]

      env = app_env(shell)

      assert LoginShellPath.resolve(env, scripted(events)) ==
               {:ok, "/Users/alice/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"}

      # The launcher's request is not passed on to the shell.
      assert_received {:started, ^shell, ["-i", "-l", "-c", command],
                       [
                         {~c"MINGA_RESOLVING_ENVIRONMENT", ~c"1"},
                         {~c"MINGA_READ_LOGIN_SHELL_PATH", false}
                       ]}

      assert command == LoginShellPath.print_command("MARK")

      # The shell exited by itself after answering, so it ran its logout files and was never stopped.
      refute_received :stopped
    end

    test "a shell still running after it answered is stopped at the deadline, keeping its answer",
         %{tmp: tmp} do
      shell = stand_in_shell(tmp, "zsh", "exit 0")
      opts = Keyword.put(scripted([{:data, "MARK/usr/local/binMARK"}]), :timeout_ms, 50)

      assert LoginShellPath.resolve(app_env(shell), opts) ==
               {:ok, "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"}

      assert_received :stopped
    end

    test "the runtime's own folders stay ahead of the shell's, so its bundled erl is the one found",
         %{tmp: tmp} do
      shell = stand_in_shell(tmp, "zsh", "exit 0")
      release = "/Applications/Minga.app/Contents/Resources/release"
      started = "#{release}/erts-17.1.2/bin:#{release}/bin:#{@launchd_path}"
      env = %{app_env(shell) | "PATH" => started}
      events = [{:data, "MARK/opt/homebrew/bin:/usr/binMARK"}, {:exit_status, 0}]

      assert LoginShellPath.resolve(env, Keyword.put(scripted(events), :runtime_root, release)) ==
               {:ok,
                "#{release}/erts-17.1.2/bin:#{release}/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
    end

    test "a shell that never answers is stopped at the timeout and the path is kept", %{tmp: tmp} do
      shell = stand_in_shell(tmp, "bash", "exit 0")
      opts = Keyword.put(scripted([{:data, "loading nvm...\n"}]), :timeout_ms, 50)

      assert LoginShellPath.resolve(app_env(shell), opts) == {:error, :timeout, shell}
      assert_received :stopped
    end

    test "a shell that fails or prints no path reports why", %{tmp: tmp} do
      shell = stand_in_shell(tmp, "zsh", "exit 0")

      assert LoginShellPath.resolve(
               app_env(shell),
               scripted([{:data, "zsh: oops\n"}, {:exit_status, 1}])
             ) ==
               {:error, {:exit_status, 1}, shell}

      assert LoginShellPath.resolve(app_env(shell), scripted([{:exit_status, 0}])) ==
               {:error, :no_path, shell}

      assert LoginShellPath.resolve(
               app_env(shell),
               scripted([{:data, "MARKMARK"}, {:exit_status, 0}])
             ) ==
               {:error, :no_path, shell}
    end

    test "a missing shell program is reported without starting anything", %{tmp: tmp} do
      missing = Path.join(tmp, "no-such-shell")

      assert LoginShellPath.resolve(app_env(missing), scripted([])) ==
               {:error, :no_shell, missing}

      refute_received {:started, _shell, _args, _env}
    end
  end

  describe "resolve/2 through a real process" do
    # Stand-in shells take the arguments a login shell gets and run the command with /bin/sh, so these tests prove the
    # command's quoting and marker handling end to end without running the user's own shell.
    test "reads the path past noise the startup files print, including the command echoed back",
         %{tmp: tmp} do
      shell =
        stand_in_shell(tmp, "zsh", ~S"""
        for command; do :; done
        echo "+ $command" >&2
        echo "Last login: today"
        printf 'oh-my-zsh is up to date' >&2
        PATH=/Users/alice/.local/bin:/usr/bin /bin/sh -c "$command"
        echo "bye"
        """)

      assert LoginShellPath.resolve(app_env(shell), timeout_ms: 5_000) ==
               {:ok, "/Users/alice/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
    end

    test "a shell that answers is left to finish its logout work before Minga goes on", %{
      tmp: tmp
    } do
      logged_out = Path.join(tmp, "logged-out")

      shell =
        stand_in_shell(tmp, "zsh", ~s"""
        for command; do :; done
        /bin/sh -c "$command"
        /bin/sleep 0.2
        : > #{logged_out}
        """)

      assert {:ok, _path} = LoginShellPath.resolve(app_env(shell), timeout_ms: 5_000)
      assert File.exists?(logged_out)
    end

    test "a hung shell is stopped within the timeout", %{tmp: tmp} do
      shell = stand_in_shell(tmp, "fish", "exec /bin/sleep 30")

      assert LoginShellPath.resolve(app_env(shell), timeout_ms: 200) == {:error, :timeout, shell}
    end

    test "a broken shell reports its exit status", %{tmp: tmp} do
      shell = stand_in_shell(tmp, "bash", "echo 'syntax error near unexpected token' >&2\nexit 2")

      assert LoginShellPath.resolve(app_env(shell), timeout_ms: 5_000) ==
               {:error, {:exit_status, 2}, shell}
    end
  end

  test "shell_args/2 follows VS Code for csh, tcsh and PowerShell" do
    assert LoginShellPath.shell_args("/bin/zsh", "cmd") == ["-i", "-l", "-c", "cmd"]
    assert LoginShellPath.shell_args("/opt/homebrew/bin/fish", "cmd") == ["-i", "-l", "-c", "cmd"]
    assert LoginShellPath.shell_args("/bin/tcsh", "cmd") == ["-ic", "cmd"]

    assert LoginShellPath.shell_args("/usr/local/bin/pwsh", "cmd") == [
             "-Login",
             "-Command",
             "cmd"
           ]
  end

  test "merge/2 keeps runtime folders first, then the shell's order, without repeats or empty entries" do
    assert LoginShellPath.merge("/a:/usr/bin::/b", "/rel/erts/bin:/usr/bin:/c:", "/rel") ==
             "/rel/erts/bin:/a:/usr/bin:/b:/c"

    # A folder that only shares a prefix with the runtime root is not the runtime's.
    assert LoginShellPath.merge("/a", "/release-other/bin:/rel/bin", "/rel/") ==
             "/rel/bin:/a:/release-other/bin"
  end

  test "explain/2 says what failed and what to do, without the path" do
    message = LoginShellPath.explain(:timeout, "/bin/zsh")

    assert message =~
             "could not read the program search path (PATH) from your login shell (/bin/zsh)"

    assert message =~ "did not finish within 10 seconds"
    assert message =~ "restart Minga"
  end

  defp app_env(shell),
    do: %{"MINGA_READ_LOGIN_SHELL_PATH" => "1", "PATH" => @launchd_path, "SHELL" => shell}

  defp scripted(events),
    do: [marker: "MARK", command_backend: {ScriptedCommand, test: self(), events: events}]

  defp stand_in_shell(tmp, name, body) do
    path = Path.join(tmp, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end
end
