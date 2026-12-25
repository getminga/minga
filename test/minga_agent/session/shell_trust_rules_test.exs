defmodule MingaAgent.Session.ShellTrustRulesTest do
  # The sandbox switch and `agent_allow_unsandboxed_commands` are read from the application's Options by the spawn,
  # and approved commands run as OS processes.
  use MingaAgent.Test.PrefixSessionCase, async: false

  alias Minga.Config.Options
  alias MingaAgent.ProjectRules
  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaAgent.ShellRules.Rule
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.Tools.SandboxPolicy.Access
  alias MingaAgent.WorkingFolder
  alias ReqLLM.StreamChunk

  setup do
    Minga.Test.SandboxEnabled.use!()
  end

  setup context do
    on_exit(fn -> Options.set(:agent_allow_unsandboxed_commands, true) end)

    # The session decides approval from its own options server. The suite turns the sandbox on for the application's.
    assert {:ok, _} = Options.set(context.options_name, :agent_sandbox_enabled, true)
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)

    spec = Enum.find(MingaAgent.Tools.specs(), &(&1.name == "shell"))
    assert :ok = ToolRegistry.register(context.registry, spec)
    :ok
  end

  defp shell(command, id, extra \\ %{}),
    do: {"shell", Map.merge(%{"command" => command}, extra), id}

  defp network(reason \\ "fetch it"), do: %{"network" => true, "reason" => reason}

  defp await_card(session) do
    assert_receive {:agent_event, ^session, {:approval_pending, %Public{} = approval}}
    approval
  end

  defp keys(%Public{offer: %Offer{actions: actions}}), do: Enum.map(actions, & &1.key)

  describe "inside the sandbox's defaults" do
    test "a command that writes the project runs without a card", context do
      File.write!(Path.join(context.project, "x.ex"), "a\n")

      session =
        start_session(context, tool_calls: [shell("perl -pi -e 's/a/b/' x.ex", "prefix-call")])

      assert :ok = Session.send_prompt(session, "edit")
      await_done(session, "shell")

      refute_received {:agent_event, ^session, {:approval_pending, _}}
      assert File.read!(Path.join(context.project, "x.ex")) == "b\n"
    end

    test "with the sandbox off, shell keeps asking as before", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_sandbox_enabled, false)
      session = start_session(context, tool_calls: [shell("echo hi", "prefix-call")])

      assert :ok = Session.send_prompt(session, "run")
      approval = await_card(session)

      assert keys(approval) == ["y", "a", "t", "n"]
      assert approval.offer.access_lines == []
      assert :ok = Session.respond_to_approval(session, approval.target, :reject)
    end
  end

  describe "a command that needs more" do
    test "asks with a card that names the access, the reason and the exact rule", context do
      session =
        start_session(context,
          tool_calls: [shell("echo one | head -1", "prefix-call", network())]
        )

      assert :ok = Session.send_prompt(session, "fetch")
      approval = await_card(session)

      assert approval.offer.access_lines == ["Network access", "Why: fetch it"]
      assert approval.offer.rule_text == "`echo` and `head` with network"
      assert keys(approval) == ["y", "l", "a", "n"]

      assert Enum.find(approval.offer.actions, &(&1.key == "l")).label ==
               "Trust `echo` and `head` with network for this session"

      assert :ok = Session.respond_to_approval(session, approval.target, :approve)
      await_done(session, "shell")
    end

    test "Trust like this lets the next command of that kind run unasked, and only that kind",
         context do
      session =
        start_session(context,
          tool_calls: [
            shell("echo one", "call-1", network()),
            shell("echo two", "call-2", network()),
            shell("wc three", "call-3", network())
          ]
        )

      assert :ok = Session.send_prompt(session, "fetch")
      first = await_card(session)
      assert :ok = Session.respond_to_approval(session, first.target, :approve_rule_session)

      assert_receive {:agent_event, ^session, {:tool_auto_approved, "call-2", "shell", :session}}

      third = await_card(session)
      assert third.target.tool_call_id == "call-3"
      assert third.offer.rule_text == "`wc` with network"
      assert :ok = Session.respond_to_approval(session, third.target, :reject)

      rule = Rule.new(["echo"], %Access{network: true})
      assert Map.has_key?(Session.list_tool_trust(session), Rule.to_key(rule))
    end

    test "a rule never covers wider access than it was granted", context do
      session =
        start_session(context,
          tool_calls: [
            shell("echo one", "call-1", network()),
            shell("echo two", "call-2", %{"unconfined" => true, "reason" => "needs more"})
          ]
        )

      assert :ok = Session.send_prompt(session, "fetch")
      first = await_card(session)
      assert :ok = Session.respond_to_approval(session, first.target, :approve_rule_session)

      second = await_card(session)
      assert second.target.tool_call_id == "call-2"

      assert [
               "Runs without the sandbox: it can read, write and reach anything you can",
               "Why: needs more"
             ] = second.offer.access_lines

      assert second.offer.rule_text == "`echo` without the sandbox"
      assert :ok = Session.respond_to_approval(session, second.target, :reject)
    end

    test "a command the parser cannot split gets the standard card and no rule", context do
      session =
        start_session(context, tool_calls: [shell("echo $HOME", "prefix-call", network())])

      assert :ok = Session.send_prompt(session, "fetch")
      approval = await_card(session)

      assert keys(approval) == ["y", "a", "t", "n"]
      assert approval.offer.rule_text == ""
      assert approval.offer.access_lines == ["Network access", "Why: fetch it"]

      assert {:error, :decision_not_offered} =
               Session.respond_to_approval(session, approval.target, :approve_rule_session)

      assert :ok = Session.respond_to_approval(session, approval.target, :reject)
    end

    test "Always for this project saves the rule, and a saved rule covers later commands",
         context do
      session =
        start_session(context,
          tool_calls: [
            shell("echo one", "call-1", network()),
            shell("echo two", "call-2", network())
          ]
        )

      assert :ok = Session.send_prompt(session, "fetch")
      first = await_card(session)
      assert "a" in keys(first)
      assert :ok = Session.respond_to_approval(session, first.target, :approve_rule_project)

      assert_receive {:agent_event, ^session, {:tool_auto_approved, "call-2", "shell", :session}}

      await_done(session, "shell")

      assert {:ok, [%Rule{prefix: ["echo"], access: %Access{network: true}}]} =
               ProjectRules.load(context.project)

      assert File.read!(ProjectRules.path(context.project)) =~ ~s(prefix = ["echo"])
    end

    test "a rule saved for the project covers a command in a new session", context do
      {:ok, _} = ProjectRules.add(context.project, [Rule.new(["echo"], %Access{network: true})])

      session =
        start_session(context, tool_calls: [shell("echo one", "prefix-call", network())])

      assert :ok = Session.send_prompt(session, "fetch")

      assert_receive {:agent_event, ^session,
                      {:tool_auto_approved, "prefix-call", "shell", :session}}

      await_done(session, "shell")
    end
  end

  describe "settings that win over rules" do
    setup context do
      {:ok, _} = ProjectRules.add(context.project, [Rule.new(["echo"], %Access{network: true})])
      :ok
    end

    test "approval :all asks even for a trusted kind of command", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)

      session =
        start_session(context, tool_calls: [shell("echo one", "prefix-call", network())])

      assert :ok = Session.send_prompt(session, "fetch")
      approval = await_card(session)
      assert keys(approval) == ["y", "a", "t", "n"]
      assert :ok = Session.respond_to_approval(session, approval.target, :reject)
    end

    test "a per-tool ask asks even for a trusted kind of command", context do
      assert {:ok, _} =
               Options.set(context.options_name, :agent_tool_permissions, %{"shell" => :ask})

      session =
        start_session(context, tool_calls: [shell("echo one", "prefix-call", network())])

      assert :ok = Session.send_prompt(session, "fetch")
      approval = await_card(session)
      assert :ok = Session.respond_to_approval(session, approval.target, :reject)
    end

    test "a per-tool deny refuses even a trusted kind of command", context do
      assert {:ok, _} =
               Options.set(context.options_name, :agent_tool_permissions, %{"shell" => :deny})

      session =
        start_session(context, tool_calls: [shell("echo one", "prefix-call", network())])

      assert :ok = Session.send_prompt(session, "fetch")
      await_done(session, "shell")
      refute_received {:agent_event, ^session, {:approval_pending, _}}
      refute_received {:agent_event, ^session, {:tool_auto_approved, _, _, _}}
    end
  end

  describe "running without the sandbox" do
    test "the card says plainly that the command runs without the sandbox", context do
      session =
        start_session(context,
          tool_calls: [shell("echo hi", "prefix-call", %{"unconfined" => true})]
        )

      assert :ok = Session.send_prompt(session, "run")
      approval = await_card(session)

      assert approval.offer.access_lines == [
               "Runs without the sandbox: it can read, write and reach anything you can"
             ]

      assert :ok = Session.respond_to_approval(session, approval.target, :approve)
      await_done(session, "shell")
    end

    test "agent_allow_unsandboxed_commands false refuses the request and tells the model to stay inside",
         context do
      assert {:ok, _} =
               Options.set(context.options_name, :agent_allow_unsandboxed_commands, false)

      assert {:ok, _} = Options.set(:agent_allow_unsandboxed_commands, false)

      session =
        start_session(context,
          tool_calls: [shell("echo hi", "prefix-call", %{"unconfined" => true})]
        )

      assert :ok = Session.send_prompt(session, "run")
      await_done(session, "shell")
      refute_received {:agent_event, ^session, {:approval_pending, _}}

      result = saved_tool_result(context, session)
      text = Enum.map_join(result.content, "", & &1.text)
      assert text =~ "agent_allow_unsandboxed_commands is false"
      assert text =~ "Work within the sandbox"
    end
  end

  describe "grants are bound to the sandbox settings they were made under" do
    test "changing a sandbox setting drops a Trust like this grant, so the next matching command asks",
         context do
      session =
        start_session(context,
          tool_calls: [
            shell("echo one", "call-1", network()),
            shell("echo two", "call-2", network()),
            shell("wc hold", "call-3", network()),
            shell("echo three", "call-4", network())
          ]
        )

      assert :ok = Session.send_prompt(session, "fetch")
      first = await_card(session)
      assert :ok = Session.respond_to_approval(session, first.target, :approve_rule_session)

      assert_receive {:agent_event, ^session, {:tool_auto_approved, "call-2", "shell", :session}}

      # A card holds the turn while a sandbox setting changes; denying it is allowed under any settings.
      hold = await_card(session)
      assert hold.target.tool_call_id == "call-3"

      assert {:ok, _} =
               Options.set(context.options_name, :agent_sandbox_allow_local_binding, true)

      assert :ok = Session.respond_to_approval(session, hold.target, :reject)

      again = await_card(session)
      assert again.target.tool_call_id == "call-4"
      assert again.offer.rule_text == "`echo` with network"

      rule = Rule.new(["echo"], %Access{network: true})
      refute Map.has_key?(Session.list_tool_trust(session), Rule.to_key(rule))
      assert :ok = Session.respond_to_approval(session, again.target, :reject)
    end

    test "changing a sandbox setting drops exact-command trust for shell", context do
      command = "echo $HOME"

      session =
        start_session(context,
          tool_calls: [
            shell(command, "call-1", network()),
            shell(command, "call-2", network()),
            shell("wc hold", "call-3", network()),
            shell(command, "call-4", network())
          ]
        )

      assert :ok = Session.send_prompt(session, "fetch")
      first = await_card(session)
      assert :ok = Session.respond_to_approval(session, first.target, :approve_session)

      assert_receive {:agent_event, ^session, {:tool_auto_approved, "call-2", "shell", :session}}

      hold = await_card(session)

      assert {:ok, _} =
               Options.set(context.options_name, :agent_sandbox_deny_write, ["~/.cache"])

      assert :ok = Session.respond_to_approval(session, hold.target, :reject)

      again = await_card(session)
      assert again.target.tool_call_id == "call-4"
      assert :ok = Session.respond_to_approval(session, again.target, :reject)
    end

    test "a card answered after the settings changed is refused, and the command is not run",
         context do
      marker = Path.join(context.project, "ran.txt")

      session =
        start_session(context,
          tool_calls: [shell("touch ran.txt", "prefix-call", network())]
        )

      assert :ok = Session.send_prompt(session, "run")
      card = await_card(session)

      assert {:ok, _} =
               Options.set(context.options_name, :agent_allow_unsandboxed_commands, false)

      assert {:error, :policy_changed} =
               Session.respond_to_approval(session, card.target, :approve_rule_session)

      await_done(session, "shell")
      refute File.exists?(marker)
      assert Session.list_tool_trust(session) == %{}

      text = Enum.map_join(saved_tool_result(context, session).content, "", & &1.text)
      assert text =~ "sandbox settings changed"
    end
  end

  describe "exact-command trust is bound to the access it was granted for" do
    # The first call is granted for the session, the same call again is covered, and the same command asking for
    # more must still show a card.
    defp assert_exact_grant_does_not_widen(context, command, base, escalation) do
      session =
        start_session(context,
          tool_calls: [
            shell(command, "call-1", base),
            shell(command, "call-2", base),
            shell(command, "call-3", escalation)
          ]
        )

      assert :ok = Session.send_prompt(session, "run")
      first = await_card(session)
      assert first.target.tool_call_id == "call-1"
      assert :ok = Session.respond_to_approval(session, first.target, :approve_session)

      assert_receive {:agent_event, ^session, {:tool_auto_approved, "call-2", "shell", :session}}

      wider = await_card(session)
      assert wider.target.tool_call_id == "call-3"
      assert :ok = Session.respond_to_approval(session, wider.target, :reject)
      await_done(session, "shell")
    end

    for {label, setting} <- [
          {"a per-tool ask", {:agent_tool_permissions, %{"shell" => :ask}}},
          {"approval :all", {:agent_tool_approval, :all}}
        ],
        {kind, escalation} <- [
          {"to run unconfined", %{"unconfined" => true}},
          {"for network", %{"network" => true}}
        ] do
      @setting setting
      @escalation escalation
      test "under #{label}, a grant for `rg foo lib` does not cover it asking #{kind}", context do
        {option, value} = @setting
        assert {:ok, _} = Options.set(context.options_name, option, value)
        assert_exact_grant_does_not_widen(context, "rg foo lib", %{}, @escalation)
      end
    end

    test "an unclassifiable command granted with network still asks to run unconfined", context do
      assert_exact_grant_does_not_widen(context, "echo $X", network(), %{"unconfined" => true})
    end

    test "an unclassifiable command granted with network still asks with extra write paths",
         context do
      assert_exact_grant_does_not_widen(
        context,
        "echo $X",
        network(),
        Map.put(network(), "write_paths", ["~/elsewhere"])
      )
    end
  end

  describe "trust for the whole shell tool" do
    setup context do
      assert {:ok, _} =
               Options.set(context.options_name, :agent_tool_permissions, %{"shell" => :ask})

      :ok
    end

    test "covers calls with the sandbox's defaults, never one asking for more", context do
      session =
        start_session(context,
          tool_calls: [
            shell("rg foo lib", "call-1"),
            shell("rg foo lib", "call-2", network()),
            shell("rg foo lib", "call-3", %{"unconfined" => true})
          ]
        )

      assert :ok = Session.set_tool_trust(session, "shell", :session)
      assert :ok = Session.send_prompt(session, "run")

      assert_receive {:agent_event, ^session, {:tool_auto_approved, "call-1", "shell", :session}}

      for id <- ["call-2", "call-3"] do
        card = await_card(session)
        assert card.target.tool_call_id == id
        assert :ok = Session.respond_to_approval(session, card.target, :reject)
      end
    end

    test "is dropped when a sandbox setting changes", context do
      session =
        start_session(context,
          tool_calls: [
            shell("rg foo lib", "call-1"),
            shell("wc hold", "call-2", network()),
            shell("rg foo lib", "call-3")
          ]
        )

      assert :ok = Session.set_tool_trust(session, "shell", :session)
      assert :ok = Session.send_prompt(session, "run")

      assert_receive {:agent_event, ^session, {:tool_auto_approved, "call-1", "shell", :session}}

      hold = await_card(session)

      assert {:ok, _} =
               Options.set(context.options_name, :agent_sandbox_allow_all_unix_sockets, true)

      assert :ok = Session.respond_to_approval(session, hold.target, :reject)

      again = await_card(session)
      assert again.target.tool_call_id == "call-3"
      refute Map.has_key?(Session.list_tool_trust(session), "shell")
      assert :ok = Session.respond_to_approval(session, again.target, :reject)
    end
  end

  describe "a request for more than the defaults asks whatever the destructive-tools list says" do
    test "with shell removed from agent_destructive_tools", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_destructive_tools, [])

      session =
        start_session(context,
          tool_calls: [
            shell("echo plain", "call-1"),
            shell("echo more", "call-2", network()),
            shell("echo more", "call-3", %{"write_paths" => ["~/elsewhere"], "reason" => "out"})
          ]
        )

      assert :ok = Session.send_prompt(session, "run")

      for id <- ["call-2", "call-3"] do
        card = await_card(session)
        assert card.target.tool_call_id == id
        assert :ok = Session.respond_to_approval(session, card.target, :reject)
      end

      await_done(session, "shell")
    end
  end

  describe "a command the sandbox denied" do
    test "tells the model how to ask, and the card for its rerun says the sandbox blocked it",
         context do
      denied = "echo Network is unreachable; exit 1"

      session =
        start_session(context,
          tool_calls: [shell(denied, "call-1"), shell(denied, "call-2", network("retry"))]
        )

      assert :ok = Session.send_prompt(session, "fetch")
      approval = await_card(session)

      assert approval.target.tool_call_id == "call-2"

      assert [
               "The sandbox blocked this command's network access. Approving reruns it with:",
               "Network access",
               "Why: retry"
             ] = approval.offer.access_lines

      assert :ok = Session.respond_to_approval(session, approval.target, :reject)
      await_done(session, "shell")

      result = saved_tool_result(context, session, "call-1")
      text = Enum.map_join(result.content, "", & &1.text)
      assert text =~ "call shell again with the same command, network: true"
    end
  end

  describe "scratch workspaces" do
    defp start_scratch_session(context, opts) do
      session_id =
        Keyword.get(opts, :session_id, "scratch-trust-#{System.unique_integer([:positive])}")

      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      provider_opts =
        [working_folder: scratch, project_root: scratch_dir]
        |> Keyword.merge(Keyword.get(opts, :provider_opts, []))

      session_opts =
        [session_id: session_id]
        |> Keyword.merge(Keyword.get(opts, :session_opts, []))

      session =
        start_session(
          context,
          opts
          |> Keyword.put(:provider_opts, provider_opts)
          |> Keyword.put(:session_opts, session_opts)
        )

      {session, session_id, scratch, scratch_dir}
    end

    defp scripted_turn_client(turns_by_count) do
      calls = :atomics.new(1, [])

      fn model, messages, options ->
        count = :atomics.add_get(calls, 1, 1)

        with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
          stream_response(model, scripted_chunks(Map.get(turns_by_count, count)))
        end
      end
    end

    defp scripted_chunks(nil),
      do: [StreamChunk.text("finished"), StreamChunk.meta(%{finish_reason: :stop})]

    defp scripted_chunks(tool_calls) when is_list(tool_calls) do
      tool_calls
      |> Enum.reverse()
      |> Enum.reduce([StreamChunk.meta(%{finish_reason: :tool_use})], fn {name, args, id}, acc ->
        [StreamChunk.tool_call(name, args, %{id: id}) | acc]
      end)
    end

    test "ignores project-local trust rules on disk and omits Always for this project", context do
      {session, _id, _scratch, scratch_dir} =
        start_scratch_session(context,
          tool_calls: [shell("echo one", "call-1", network())]
        )

      {:ok, _} = ProjectRules.add(scratch_dir, [Rule.new(["echo"], %Access{network: true})])

      assert :ok = Session.send_prompt(session, "fetch")
      approval = await_card(session)

      refute_received {:agent_event, ^session, {:tool_auto_approved, _, _, _}}
      assert keys(approval) == ["y", "l", "n"]
      assert approval.offer.project_root == nil
      refute Enum.any?(approval.offer.actions, &(&1.decision == :approve_rule_project))

      assert {:error, :decision_not_offered} =
               Session.respond_to_approval(session, approval.target, :approve_rule_project)

      assert :ok = Session.respond_to_approval(session, approval.target, :reject)
      await_done(session, "shell")
    end

    test "cannot sneak a project-level grant via explicit :approve_rule_project or :project scope",
         context do
      {session, _id, _scratch, scratch_dir} =
        start_scratch_session(context,
          tool_calls: [shell("echo one", "call-1", network())]
        )

      assert {:error, :invalid_scope} =
               GenServer.call(session, {:set_tool_trust, "shell", :project})

      assert :ok = Session.send_prompt(session, "fetch")
      approval = await_card(session)

      assert {:error, :decision_not_offered} =
               Session.respond_to_approval(session, approval.target, :approve_rule_project)

      assert {:error, :decision_not_offered} =
               GenServer.call(session, {:respond_to_approval, approval.target, :project})

      refute File.exists?(ProjectRules.path(scratch_dir))
      assert Session.list_tool_trust(session) == %{}

      assert :ok = Session.respond_to_approval(session, approval.target, :approve_rule_session)
      await_done(session, "shell")
      refute File.exists?(ProjectRules.path(scratch_dir))
    end

    test "follows the user's approval policy in scratch (:none runs without asking)",
         context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :none)

      {none_session, _id, _scratch, _scratch_dir} =
        start_scratch_session(context,
          tool_calls: [shell("echo one", "call-none", network())]
        )

      assert :ok = Session.send_prompt(none_session, "fetch")
      await_done(none_session, "shell")
      refute_received {:agent_event, ^none_session, {:approval_pending, _}}
    end

    test "follows the user's approval policy in scratch (:all shows standard card)", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)

      {all_session, _id, _scratch, _scratch_dir} =
        start_scratch_session(context,
          tool_calls: [shell("echo one", "call-all", network())]
        )

      assert :ok = Session.send_prompt(all_session, "fetch")
      approval = await_card(all_session)
      assert keys(approval) == ["y", "a", "t", "n"]
      assert approval.offer.project_root == nil
      assert :ok = Session.respond_to_approval(all_session, approval.target, :reject)
      await_done(all_session, "shell")
    end

    test "Trust like this still works for the session in scratch without writing project rules",
         context do
      {session, _id, _scratch, scratch_dir} =
        start_scratch_session(context,
          tool_calls: [
            shell("echo one", "call-1", network()),
            shell("echo two", "call-2", network())
          ]
        )

      assert :ok = Session.send_prompt(session, "fetch")
      first = await_card(session)
      assert keys(first) == ["y", "l", "n"]
      assert :ok = Session.respond_to_approval(session, first.target, :approve_rule_session)

      assert_receive {:agent_event, ^session, {:tool_auto_approved, "call-2", "shell", :session}}
      await_done(session, "shell")
      refute File.exists?(ProjectRules.path(scratch_dir))
    end

    test "restoring a persisted scratch session still ignores scratch rules and omits project grants",
         context do
      session_id = "scratch-restore-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      client =
        scripted_turn_client(%{
          2 => [shell("echo restored", "call-restored", network())]
        })

      first =
        start_session(context,
          session_opts: [session_id: session_id],
          provider_opts: [working_folder: scratch, project_root: scratch_dir, llm_client: client]
        )

      assert :ok = Session.send_prompt(first, "save scratch session")
      await_idle(first)
      stop_supervised!({:session, context.suffix})

      {:ok, _} = ProjectRules.add(scratch_dir, [Rule.new(["echo"], %Access{network: true})])

      reopened =
        start_session(context,
          provider_opts: [working_folder: {:unavailable, :none}, llm_client: client]
        )

      assert :ok = Session.load_session(reopened, session_id)
      assert Session.working_folder(reopened) == scratch

      assert :ok = Session.send_prompt(reopened, "escalate after restore")
      approval = await_card(reopened)

      assert keys(approval) == ["y", "l", "n"]
      assert approval.offer.project_root == nil

      assert {:error, :decision_not_offered} =
               Session.respond_to_approval(reopened, approval.target, :approve_rule_project)

      assert :ok = Session.respond_to_approval(reopened, approval.target, :reject)
      await_done(reopened, "shell")
    end

    test "moving from scratch to a real project restores project trust rules and project-level grants under policy",
         context do
      {:ok, _} = ProjectRules.add(context.project, [Rule.new(["echo"], %Access{network: true})])

      session_id = "scratch-move-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      client =
        scripted_turn_client(%{
          1 => [
            shell("echo two", "call-project-trusted", network()),
            shell("wc three", "call-project-uncovered", network())
          ],
          3 => [shell("echo three", "call-project-all", network())]
        })

      session =
        start_session(context,
          session_opts: [session_id: session_id],
          provider_opts: [working_folder: scratch, project_root: scratch_dir, llm_client: client]
        )

      assert Session.working_folder(session) == scratch
      assert :ok = Session.change_working_folder(session, {:project, context.project})
      assert Session.working_folder(session) == {:project, context.project}

      # Under :destructive: project's echo rule auto-approves, and uncovered wc offers "a" and saves to project.
      assert :ok = Session.send_prompt(session, "in project")

      assert_receive {:agent_event, ^session,
                      {:tool_auto_approved, "call-project-trusted", "shell", :session}}

      project_card = await_card(session)
      assert project_card.target.tool_call_id == "call-project-uncovered"
      assert keys(project_card) == ["y", "l", "a", "n"]
      assert project_card.offer.project_root == context.project

      assert :ok =
               Session.respond_to_approval(session, project_card.target, :approve_rule_project)

      await_done(session, "shell")

      assert {:ok, saved} = ProjectRules.load(context.project)
      assert Rule.new(["wc"], %Access{network: true}) in saved

      # Existing :all policy still asks even for a project-trusted command.
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)
      assert :ok = Session.send_prompt(session, "under all policy")
      all_card = await_card(session)
      assert all_card.target.tool_call_id == "call-project-all"
      assert keys(all_card) == ["y", "a", "t", "n"]
      assert :ok = Session.respond_to_approval(session, all_card.target, :reject)
      await_done(session, "shell")
    end

    test "regular plain folder scope still loads and saves project-level trust rules", context do
      plain_dir = Path.join(context.dir, "plain-folder")
      File.mkdir_p!(plain_dir)
      File.chmod!(plain_dir, 0o700)

      session =
        start_session(context,
          provider_opts: [working_folder: {:folder, plain_dir}, project_root: plain_dir],
          tool_calls: [shell("echo one", "call-folder", network())]
        )

      assert :ok = Session.send_prompt(session, "fetch")
      card = await_card(session)
      assert keys(card) == ["y", "l", "a", "n"]
      assert card.offer.project_root == plain_dir
      assert :ok = Session.respond_to_approval(session, card.target, :approve_rule_project)
      await_done(session, "shell")

      assert {:ok, [%Rule{prefix: ["echo"], access: %Access{network: true}}]} =
               ProjectRules.load(plain_dir)
    end

    test "local subagent spawned from scratch inherits scratch scope, ignores scratch rules, and cannot grant project trust",
         context do
      prev_approval = Options.get(:agent_tool_approval)
      assert {:ok, _} = Options.set(:agent_tool_approval, :destructive)
      on_exit(fn -> Options.set(:agent_tool_approval, prev_approval) end)

      owner = self()
      calls = :atomics.new(1, [])

      child_client = fn model, messages, options ->
        count = :atomics.add_get(calls, 1, 1)

        with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
          if count == 1 do
            send(owner, {:child_transport_ready, self()})

            receive do
              :proceed -> :ok
            after
              Application.fetch_env!(:ex_unit, :assert_receive_timeout) ->
                raise "test did not release child transport"
            end

            stream_response(
              model,
              scripted_chunks([shell("echo child", "child-call-1", network())])
            )
          else
            stream_response(model, scripted_chunks(nil))
          end
        end
      end

      sessions =
        start_supervised!(
          {DynamicSupervisor,
           name: :"scratch_child_sessions_#{context.suffix}", strategy: :one_for_one},
          id: :scratch_child_sessions
        )

      runners =
        start_supervised!(
          {DynamicSupervisor,
           name: :"scratch_child_runners_#{context.suffix}", strategy: :one_for_one},
          id: :scratch_child_runners
        )

      manager =
        start_supervised!(
          {SessionManager,
           name: :"scratch_child_manager_#{context.suffix}",
           session_supervisor: sessions,
           artifact_runtime: context.runtime,
           background_provider_opts: [
             model_resolver_opts: context.resolver_opts,
             credential_opts: context.credential_opts,
             tool_registry: context.registry,
             project_root: context.project,
             llm_client: child_client,
             max_retries: 0
           ]}
        )

      {parent, _id, scratch, scratch_dir} =
        start_scratch_session(context,
          session_opts: [
            session_manager: manager,
            child_supervisor: runners
          ]
        )

      {:ok, _} = ProjectRules.add(scratch_dir, [Rule.new(["echo"], %Access{network: true})])

      assert {:ok, [%{id: child_id}]} =
               Session.spawn_children(parent, "scratch subagent context", [
                 %{agent: :task, task: "check scratch shell trust"}
               ])

      assert_receive {:child_transport_ready, transport_pid}
      assert {:ok, %{session_id: child_session_id}} = Session.child(parent, child_id)
      assert {:ok, child} = SessionManager.get_session(manager, child_session_id)
      assert Session.working_folder(child) == scratch

      assert :ok = Session.subscribe(child, self())
      send(transport_pid, :proceed)

      approval = await_card(child)
      refute_received {:agent_event, ^child, {:tool_auto_approved, _, _, _}}
      assert keys(approval) == ["y", "l", "n"]
      assert approval.offer.project_root == nil
      refute Enum.any?(approval.offer.actions, &(&1.decision == :approve_rule_project))

      assert {:error, :decision_not_offered} =
               Session.respond_to_approval(child, approval.target, :approve_rule_project)

      assert {:error, :invalid_scope} =
               GenServer.call(child, {:set_tool_trust, "shell", :project})

      assert :ok = Session.respond_to_approval(child, approval.target, :reject)
      await_done(child, "shell")

      # Scratch permissions file still has only the pre-existing rule (nothing written by the child).
      assert {:ok, [%Rule{prefix: ["echo"], access: %Access{network: true}}]} =
               ProjectRules.load(scratch_dir)
    end
  end
end
