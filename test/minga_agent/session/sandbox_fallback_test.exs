defmodule MingaAgent.Session.SandboxFallbackTest do
  # Approved commands run as OS processes.
  use MingaAgent.Test.PrefixSessionCase, async: false

  alias Minga.Config.Options
  alias Minga.Test.PassthroughSandboxBackend
  alias Minga.Test.UnavailableSandboxBackend
  alias MingaAgent.Session
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target

  setup context do
    Minga.Events.subscribe(:log_message)

    assert {:ok, _} = Options.set(context.options_name, :agent_destructive_tools, ["shell"])
    assert {:ok, _} = Options.set(context.options_name, :agent_sandbox_enabled, true)
    :ok
  end

  @spec start_sandbox_session(map(), keyword()) :: pid()
  defp start_sandbox_session(context, opts) do
    backend = Map.get(context, :sandbox_backend, PassthroughSandboxBackend)
    session_opts = Keyword.put(Keyword.get(opts, :session_opts, []), :sandbox_backend, backend)
    start_session(context, Keyword.put(opts, :session_opts, session_opts))
  end

  describe "when the sandbox is unavailable" do
    @describetag sandbox_backend: UnavailableSandboxBackend

    test "a command asks for approval, then runs unconfined", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)
      proof = Path.join(context.project, "unconfined.txt")

      session =
        start_sandbox_session(context,
          tool_calls: [{"shell", %{"command" => "echo ran > unconfined.txt"}, "prefix-call"}]
        )

      assert :ok = Session.send_prompt(session, "run it")

      assert_receive {:agent_event, ^session,
                      {:approval_pending, %Public{target: %Target{} = target}}}

      refute File.exists?(proof)
      assert :ok = Session.respond_to_approval(session, target, :approve)
      await_done(session, "shell")

      assert File.exists?(proof)
    end

    for {name, args} <- [
          {"grep", %{"pattern" => "nothing"}},
          {"find", %{"pattern" => "*.nothing"}},
          {"git_status", %{}},
          {"git_log", %{}}
        ] do
      provider_opts =
        if String.starts_with?(name, "git_"), do: [git_backend: Minga.Git.System], else: []

      test "#{name} asks too, so a read-only command tool cannot skip approval", context do
        name = unquote(name)
        assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)
        register_builtin(context, name)

        session =
          start_sandbox_session(context,
            tool_calls: [{name, unquote(Macro.escape(args)), "prefix-call"}],
            provider_opts: unquote(provider_opts)
          )

        assert :ok = Session.send_prompt(session, "use #{name}")

        assert_receive {:agent_event, ^session,
                        {:approval_pending, %Public{target: %Target{} = target}}},
                       Application.fetch_env!(:ex_unit, :assert_receive_timeout),
                       "#{name} ran without approval while the sandbox was unavailable"

        assert :ok = Session.respond_to_approval(session, target, :reject)
      end
    end

    test "a tool that does not start a process is unaffected", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)
      File.write!(target(context), "read fixture")

      session =
        start_sandbox_session(context,
          tool_calls: [{"read_file", %{"path" => "effect.txt"}, "prefix-call"}]
        )

      assert :ok = Session.send_prompt(session, "read")
      await_done(session, "read_file")
      refute_received {:agent_event, ^session, {:approval_pending, _}}
    end

    test "approval :none still means no prompts", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :none)

      session =
        start_sandbox_session(context,
          tool_calls: [{"shell", %{"command" => "echo ran > none.txt"}, "prefix-call"}]
        )

      assert :ok = Session.send_prompt(session, "run it")
      await_done(session, "shell")

      refute_received {:agent_event, ^session, {:approval_pending, _}}
      assert File.exists?(Path.join(context.project, "none.txt"))
    end

    test "tells the user once per session, in the transcript and in *Messages*", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :none)

      session =
        start_sandbox_session(context,
          tool_calls: [
            {"shell", %{"command" => "true"}, "first-call"},
            {"shell", %{"command" => "true"}, "second-call"}
          ]
        )

      assert :ok = Session.send_prompt(session, "run twice")

      assert_receive {:agent_event, ^session, {:warning, warning}}
      assert warning =~ "running without the sandbox"
      assert warning =~ "agent_tool_approval setting"
      assert warning =~ "defaults to no prompts"
      assert warning =~ "agent_sandbox_fail_if_unavailable"

      assert_receive {:minga_event, :log_message, %{text: ^warning}}

      assert_receive {:agent_event, ^session, {:tool_ended, %{name: "shell"}}}
      assert_receive {:agent_event, ^session, {:tool_ended, %{name: "shell"}}}
      await_idle(session)

      refute_received {:agent_event, ^session, {:warning, _}}
      refute_received {:minga_event, :log_message, %{text: ^warning}}

      notices =
        session
        |> Session.messages()
        |> Enum.filter(&match?({:system, ^warning, _level}, &1))

      assert [_only_notice] = notices
    end

    test "with :agent_sandbox_fail_if_unavailable the command is refused before approval, without a warning",
         context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)

      assert {:ok, _} =
               Options.set(context.options_name, :agent_tool_permissions, %{"shell" => :ask})

      assert {:ok, _} =
               Options.set(context.options_name, :agent_sandbox_fail_if_unavailable, true)

      session =
        start_sandbox_session(context,
          tool_calls: [{"shell", %{"command" => "echo ran > refused.txt"}, "prefix-call"}]
        )

      assert :ok = Session.send_prompt(session, "run it")
      await_done(session, "shell")

      refute File.exists?(Path.join(context.project, "refused.txt"))
      refute_received {:agent_event, ^session, {:approval_pending, _}}
      refute_received {:agent_event, ^session, {:warning, _}}

      text =
        context
        |> saved_tool_result(session)
        |> Map.fetch!(:content)
        |> Enum.map_join("", & &1.text)

      assert text =~ "Command not run:"
      assert text =~ "agent_sandbox_fail_if_unavailable"
    end

    test "with the refusal option a read-only tool does not gain a fallback approval", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)

      assert {:ok, _} =
               Options.set(context.options_name, :agent_sandbox_fail_if_unavailable, true)

      register_builtin(context, "git_status")

      session =
        start_sandbox_session(context,
          tool_calls: [{"git_status", %{}, "prefix-call"}],
          provider_opts: [git_backend: Minga.Git.System]
        )

      assert :ok = Session.send_prompt(session, "status")
      await_done(session, "git_status")

      refute_received {:agent_event, ^session, {:approval_pending, _}}
      result = saved_tool_result(context, session)
      assert result.metadata.is_error
      assert Enum.map_join(result.content, "", & &1.text) =~ "Command not run:"
    end
  end

  describe "excluded commands" do
    test "run unconfined through approval, and only the listed ones", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)

      assert {:ok, _} =
               Options.set(context.options_name, :agent_sandbox_excluded_commands, ["echo *"])

      session =
        start_sandbox_session(context,
          tool_calls: [{"shell", %{"command" => "echo listed > excluded.txt"}, "prefix-call"}]
        )

      assert :ok = Session.send_prompt(session, "run it")

      # A redirection keeps the call sandboxed, and a sandboxed command that asks for nothing beyond the
      # defaults runs without asking: the sandbox, not an approval, confines it.
      await_done(session, "shell")
      refute_received {:agent_event, ^session, {:approval_pending, _}}
    end

    test "an excluded read-only-looking tool still asks, because nothing confines it", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)
      assert {:ok, _} = Options.set(context.options_name, :agent_destructive_tools, [])

      assert {:ok, _} =
               Options.set(context.options_name, :agent_sandbox_excluded_commands, ["echo *"])

      session =
        start_sandbox_session(context,
          tool_calls: [{"shell", %{"command" => "echo hi"}, "prefix-call"}]
        )

      assert :ok = Session.send_prompt(session, "run it")

      assert_receive {:agent_event, ^session,
                      {:approval_pending, %Public{target: %Target{} = target}}},
                     Application.fetch_env!(:ex_unit, :assert_receive_timeout),
                     "an excluded command ran without approval"

      refute_received {:agent_event, ^session, {:warning, _}}
      assert :ok = Session.respond_to_approval(session, target, :approve)
      await_done(session, "shell")
    end
  end

  describe "when the sandbox is off (the default)" do
    @tag sandbox_backend: UnavailableSandboxBackend
    test "an unavailable backend changes nothing: no warning, no extra approval, command runs",
         context do
      assert {:ok, _} = Options.set(context.options_name, :agent_sandbox_enabled, false)
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)
      register_builtin(context, "grep")

      session =
        start_sandbox_session(context,
          tool_calls: [{"grep", %{"pattern" => "nothing"}, "prefix-call"}]
        )

      assert :ok = Session.send_prompt(session, "search")
      await_done(session, "grep")

      refute_received {:agent_event, ^session, {:approval_pending, _}}
      refute_received {:agent_event, ^session, {:warning, _}}
      refute_received {:minga_event, :log_message, %{text: "Agent commands are running" <> _}}

      result = saved_tool_result(context, session)
      refute result.metadata.is_error
      assert Enum.map_join(result.content, "", & &1.text) =~ "No matches found."
    end
  end

  describe "when the sandbox is available" do
    test "commands follow the normal approval policy and no warning appears", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)

      register_builtin(context, "git_status")
      File.write!(Path.join(context.project, "untracked.txt"), "Git status fixture")

      session =
        start_sandbox_session(context,
          tool_calls: [{"git_status", %{}, "prefix-call"}],
          provider_opts: [git_backend: Minga.Git.System]
        )

      assert :ok = Session.send_prompt(session, "status")
      await_done(session, "git_status")

      refute_received {:agent_event, ^session, {:approval_pending, _}}
      result = saved_tool_result(context, session)
      refute result.metadata.is_error
      assert Enum.map_join(result.content, "", & &1.text) =~ "untracked.txt"
      refute_received {:agent_event, ^session, {:warning, _}}
      refute_received {:minga_event, :log_message, %{text: "Agent commands are running" <> _}}
    end
  end

  # The fixture registry holds only the tools a test registers.
  @spec register_builtin(map(), String.t()) :: :ok
  defp register_builtin(context, name) do
    if String.starts_with?(name, "git_") and not File.dir?(Path.join(context.project, ".git")) do
      # Sessions declare the git tools only inside a repository.
      {_, 0} =
        System.cmd("git", ["init", "-q"],
          cd: context.project,
          env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
        )
    end

    spec = Enum.find(MingaAgent.Tools.specs(), &(&1.name == name))
    assert :ok = ToolRegistry.register(context.registry, spec)
  end
end
