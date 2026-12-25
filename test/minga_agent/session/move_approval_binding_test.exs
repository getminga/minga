defmodule MingaAgent.Session.MoveApprovalBindingTest do
  # End-to-end tests exercise move_to_project through Native + Session + ProjectMove (which runs git init).
  use MingaAgent.Test.PrefixSessionCase, async: false

  alias Minga.Config.Options
  alias MingaAgent.Event
  alias MingaAgent.Session
  alias MingaAgent.Session.TurnExecution
  alias MingaAgent.ToolApproval.MoveBinding
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ProjectMove

  defp await_card(session) do
    assert_receive {:agent_event, ^session, {:approval_pending, %Public{} = approval}}
    approval
  end

  defp start_scratch_session(context, tool_calls, opts \\ []) do
    session_id = "move-binding-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    provider_opts =
      Keyword.merge(
        [working_folder: scratch, project_root: scratch_dir],
        Keyword.get(opts, :provider_opts, [])
      )

    session =
      start_session(context,
        session_id: session_id,
        tool_calls: tool_calls,
        provider_opts: provider_opts
      )

    {session, session_id, scratch}
  end

  describe "move_to_project approval choices and reusable trust exclusion" do
    test "shows resolved destination and creation status, offers only Allow once and Deny, and always re-asks on later calls",
         context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :none)

      assert {:ok, _} =
               Options.set(context.options_name, :agent_tool_permissions, %{
                 "move_to_project" => "allow"
               })

      existing = Path.join(context.dir, "existing-dest")
      missing = Path.join(context.dir, "new-dest")
      File.mkdir_p!(Path.join(existing, ".git"))
      {:ok, canon_existing} = Minga.Project.Root.canonical_path(existing)
      {:ok, canon_dir} = Minga.Project.Root.canonical_path(context.dir)
      canon_missing = Path.join(canon_dir, "new-dest")

      {session, _id, scratch} =
        start_scratch_session(context, [
          {"move_to_project", %{"path" => existing}, "move-1"},
          {"move_to_project", %{"path" => existing}, "move-2"},
          {"move_to_project", %{"path" => missing}, "move-3"}
        ])

      assert :ok = Session.set_tool_trust(session, "move_to_project", :session)
      assert :ok = Session.set_tool_trust(session, "move_to_project", :turn)
      assert Session.list_tool_trust(session) == %{}

      assert :ok = Session.send_prompt(session, "Propose project moves")

      first = await_card(session)
      assert first.name == "move_to_project"
      assert "target: #{canon_existing}" in first.preview.lines
      assert "status: existing directory" in first.preview.lines
      assert first.offer.actions == Offer.single_request().actions
      assert first.offer.access_lines == ["Destination: #{canon_existing}", "Existing directory"]

      assert {:error, :decision_not_offered} =
               Session.respond_to_approval(session, first.target, :approve_session)

      assert {:error, :decision_not_offered} =
               Session.respond_to_approval(session, first.target, :approve_turn)

      assert :ok = Session.respond_to_approval(session, first.target, :approve)

      assert_receive {:agent_event, ^session,
                      {:move_to_project_requested, _, ^canon_existing, false,
                       %MoveBinding{create?: false}}}

      # Same path in a later call still requires its own approval.
      second = await_card(session)
      assert second.target.tool_call_id == "move-2"
      assert second.offer.actions == Offer.single_request().actions
      assert second.offer.access_lines == ["Destination: #{canon_existing}", "Existing directory"]
      assert :ok = Session.respond_to_approval(session, second.target, :reject)

      # New non-existent destination shows creation + git init status and its own approval.
      third = await_card(session)
      assert third.target.tool_call_id == "move-3"
      assert "target: #{canon_missing}" in third.preview.lines
      assert "status: will be created and initialized with git init" in third.preview.lines
      assert third.offer.actions == Offer.single_request().actions

      assert third.offer.access_lines == [
               "Destination: #{canon_missing}",
               "Will create and initialize with git init"
             ]

      assert :ok = Session.respond_to_approval(session, third.target, :reject)

      await_done(session, "move_to_project")
      assert Session.list_tool_trust(session) == %{}
      assert Session.working_folder(session) == scratch
    end

    test "TurnExecution never stores or matches trust for move_to_project" do
      execution = TurnExecution.new()
      assert TurnExecution.put_trust(execution, "move_to_project", :session) == execution

      assert TurnExecution.put_bound_trust(execution, "move_to_project", :turn, "gen") ==
               execution

      seeded = %{execution | trust_levels: %{"move_to_project" => :session}}

      event = %Event.ToolApproval{
        tool_call_id: "tc-move",
        name: "move_to_project",
        args: %{"path" => "/tmp/project"},
        reply_to: self()
      }

      assert TurnExecution.trusted_scope(seeded, event) == nil
    end

    test "auto_approve tool_approval_policy does not auto-approve move_to_project", context do
      target_dir = Path.join(context.dir, "auto-approve-check")

      {session, _id, _scratch} =
        start_scratch_session(context, [{"move_to_project", %{"path" => target_dir}, "move-1"}])

      # Reconfigure via :sys.replace_state only to verify the Session policy guard directly.
      :sys.replace_state(session, fn state ->
        %{state | tool_approval_policy: {:auto_approve, :session}}
      end)

      assert :ok = Session.send_prompt(session, "Move project")
      card = await_card(session)
      assert card.name == "move_to_project"
      assert :ok = Session.respond_to_approval(session, card.target, :reject)
      await_done(session, "move_to_project")
    end
  end

  describe "stale move_to_project destination binding during approval and invocation" do
    test "rejects approval when creation status changes while waiting and allows approving a new request",
         context do
      dest = Path.join(context.dir, "race-create")
      {:ok, canon_dir} = Minga.Project.Root.canonical_path(context.dir)
      canon_dest = Path.join(canon_dir, "race-create")

      {session, _id, scratch} =
        start_scratch_session(context, [
          {"move_to_project", %{"path" => dest}, "move-stale"},
          {"move_to_project", %{"path" => dest}, "move-fresh"}
        ])

      assert :ok = Session.send_prompt(session, "Move to race-create")
      stale_card = await_card(session)
      assert "target: #{canon_dest}" in stale_card.preview.lines
      assert "status: will be created and initialized with git init" in stale_card.preview.lines

      # Directory is created externally while the card waits for approval.
      File.mkdir_p!(dest)

      assert {:error, :move_target_changed} =
               Session.respond_to_approval(session, stale_card.target, :approve)

      assert_receive {:agent_event, ^session,
                      {:approval_resolved, %Target{tool_call_id: "move-stale"}, :reject}}

      refute_received {:agent_event, ^session, {:move_to_project_requested, _, _, _, _}}

      # Next call gets a fresh card reflecting the current existing directory status.
      fresh_card = await_card(session)
      assert fresh_card.target.tool_call_id == "move-fresh"
      assert "target: #{canon_dest}" in fresh_card.preview.lines
      assert "status: existing directory" in fresh_card.preview.lines
      assert :ok = Session.respond_to_approval(session, fresh_card.target, :approve)

      assert_receive {:agent_event, ^session,
                      {:move_to_project_requested, _sid, ^canon_dest, false,
                       %MoveBinding{create?: false} = binding}}

      await_done(session, "move_to_project")
      assert Session.working_folder(session) == scratch

      stale_result = saved_tool_result(context, session, "move-stale")
      assert stale_result.metadata.is_error
      assert Enum.map_join(stale_result.content, "", & &1.text) =~ "changed"

      # Executing the fresh bound move works cleanly once idle.
      assert {:ok, ^canon_dest, false, false} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 false,
                 move_binding: binding
               )

      assert Session.working_folder(session) == {:folder, canon_dest}
    end

    test "rejects approval when resolved destination symlink changes while waiting", context do
      dest_a = Path.join(context.dir, "dest-a")
      dest_b = Path.join(context.dir, "dest-b")
      File.mkdir_p!(dest_a)
      File.mkdir_p!(dest_b)
      link = Path.join(context.dir, "proj-link")
      File.ln_s!(dest_a, link)
      {:ok, canon_a} = Minga.Project.Root.canonical_path(dest_a)

      {session, _id, scratch} =
        start_scratch_session(context, [{"move_to_project", %{"path" => link}, "move-link"}])

      assert :ok = Session.send_prompt(session, "Move via alias")
      card = await_card(session)
      assert "target: #{canon_a}" in card.preview.lines

      File.rm!(link)
      File.ln_s!(dest_b, link)

      assert {:error, :move_target_changed} =
               Session.respond_to_approval(session, card.target, :approve)

      refute_received {:agent_event, ^session, {:move_to_project_requested, _, _, _, _}}
      await_done(session, "move_to_project")
      assert Session.working_folder(session) == scratch
    end

    test "still allows rejecting a stale move_to_project card", context do
      dest = Path.join(context.dir, "stale-deny")

      {session, _id, scratch} =
        start_scratch_session(context, [{"move_to_project", %{"path" => dest}, "move-deny"}])

      assert :ok = Session.send_prompt(session, "Move")
      card = await_card(session)
      File.mkdir_p!(dest)

      assert :ok = Session.respond_to_approval(session, card.target, :reject)
      refute_received {:agent_event, ^session, {:move_to_project_requested, _, _, _, _}}
      await_done(session, "move_to_project")
      assert Session.working_folder(session) == scratch
    end

    test "rejects stale binding inside move_to_project_invocation when target changes after respond_to_approval",
         context do
      dest = Path.join(context.dir, "race-after-approve")
      session_id = "move-binding-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      hook = %MingaAgent.Hooks.Hook{
        event: :pre_tool_use,
        tool_pattern: "move_to_project",
        command: "true"
      }

      hook_runner = fn matched_hook, _payload ->
        # Mutate the destination after respond_to_approval(:approve) succeeded, before MoveToProject calls Session.
        File.mkdir_p!(dest)
        MingaAgent.Hooks.Result.allow(matched_hook)
      end

      session =
        start_session(context,
          session_id: session_id,
          tool_calls: [{"move_to_project", %{"path" => dest}, "move-race"}],
          working_folder: scratch,
          project_root: scratch_dir,
          provider_opts: [
            working_folder: scratch,
            project_root: scratch_dir,
            hook_runner: hook_runner,
            config: %MingaAgent.Config{
              tool_approval: Options.get(context.options_name, :agent_tool_approval),
              tool_permissions: Options.get(context.options_name, :agent_tool_permissions),
              destructive_tools: Options.get(context.options_name, :agent_destructive_tools),
              agent_hooks: [hook]
            }
          ]
        )

      assert :ok = Session.send_prompt(session, "Move after approval race")
      card = await_card(session)
      assert :ok = Session.respond_to_approval(session, card.target, :approve)

      await_done(session, "move_to_project")
      refute_received {:agent_event, ^session, {:move_to_project_requested, _, _, _, _}}

      result = saved_tool_result(context, session, "move-race")
      assert result.metadata.is_error
      assert Enum.map_join(result.content, "", & &1.text) =~ "changed after approval"
      assert Session.working_folder(session) == scratch
    end
  end
end
