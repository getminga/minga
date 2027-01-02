defmodule MingaEditor.Shell.Traditional.ProjectTrustDrawerTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.StructuredListEncoder
  alias Minga.Project.Consent
  alias Minga.RenderModel.UI.StructuredList
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Input.ProjectTrustDrawer, as: InputHandler
  alias MingaEditor.Input.SnapshotDrawer, as: SnapshotDrawerInput
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.ProjectTrustDrawer
  alias MingaEditor.Shell.Traditional.ProjectTrustDrawerWorkflow
  alias MingaEditor.Shell.Traditional.ProjectTrustWorkflow
  alias MingaEditor.Shell.Traditional.SnapshotDrawer

  @moduletag :tmp_dir

  defp make_untrusted_project(%{tmp_dir: dir}) do
    root = Path.join(dir, "repo")
    store = Path.join(dir, "trusted-projects.json")
    File.mkdir_p!(Path.join([root, ".minga", "plugins", "local_plugin"]))
    File.mkdir_p!(Path.join([root, ".agents", "skills", "deploy"]))
    File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")

    File.write!(
      Path.join([root, ".minga", "mcp.json"]),
      ~s({"mcpServers":{"github":{"command":"true","args":["--stdio"],"env":{"TOKEN":"x"}}}})
    )

    File.write!(Path.join(root, "AGENTS.md"), "Project instructions\n")

    File.write!(
      Path.join([root, ".agents", "skills", "deploy", "SKILL.md"]),
      "---\nname: deploy\ndescription: Deploy checks\n---\nCheck things.\n"
    )

    {root, store}
  end

  defp enable_semantic_ui(state) do
    caps = %{state.frontend.capabilities | semantic_ui: true, frontend_type: :native_macos}
    %{state | frontend: %{state.frontend | capabilities: caps}}
  end

  test "StructuredListBuilder projects untrusted, trusted, changed, empty, and refused states cleanly",
       ctx do
    {root, store} = make_untrusted_project(ctx)
    untrusted = ProjectTrustDrawer.inspect_root(1, root, store_path: store)

    assert untrusted.status == :never_trusted
    list = StructuredListBuilder.build_project_trust(untrusted, true)

    assert list.surface_id == :snapshot_drawer
    assert list.title == "Project Trust"
    assert list.status == :waiting
    assert list.subtitle =~ "Untrusted"
    assert list.banner.tone == :warning
    assert list.banner.action_id == "trust_project"
    assert list.banner.action_label == "Trust project"
    assert Enum.map(list.controls, & &1.action_id) == ["trust_project", "close"]

    headers =
      list.rows
      |> Enum.filter(&(Bitwise.band(&1.flags, StructuredList.row_section_header()) != 0))
      |> Enum.map(& &1.title)

    assert headers == [
             "Project Config",
             "MCP Servers",
             "Plugins",
             "Agent Instructions",
             "Agent Skills"
           ]

    # Wire encoder accepts the semantic model without errors.
    {encoded, _caches} = StructuredListEncoder.encode(list, %Caches{})
    assert is_binary(encoded)
    assert byte_size(encoded) > 0

    {:ok, _canon, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)
    trusted = ProjectTrustDrawer.inspect_root(2, root, store_path: store)
    assert trusted.status == :trusted
    trusted_list = StructuredListBuilder.build_project_trust(trusted, true)
    assert trusted_list.status == :ready
    assert trusted_list.banner.tone == :success
    assert Enum.map(trusted_list.controls, & &1.action_id) == ["revoke_trust", "close"]

    empty_root = Path.join(ctx.tmp_dir, "empty")
    File.mkdir_p!(empty_root)
    empty = ProjectTrustDrawer.inspect_root(3, empty_root, store_path: store)
    assert empty.status == :empty
    empty_list = StructuredListBuilder.build_project_trust(empty, true)
    assert empty_list.status == :empty
    assert empty_list.empty.title == "Nothing to trust in this project."
  end

  test "open_auto arms single-letter approval briefly while deliberate click trusts immediately",
       %{tmp_dir: _dir} = raw_ctx do
    ctx = Map.merge(raw_ctx, start_editor(""))
    {root, store} = make_untrusted_project(ctx)

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      state
      |> enable_semantic_ui()
      |> ProjectTrustWorkflow.on_project_activated(root, store_path: store)
    end)

    state = editor_state(ctx)
    assert %ProjectTrustDrawer{status: :never_trusted} = ProjectTrustDrawerWorkflow.shown(state)
    assert ProjectTrustDrawerWorkflow.focused?(state)

    # Immediate keyboard `t` is ignored during arming window so stray typing cannot auto-trust.
    still_arming = ProjectTrustDrawerWorkflow.trust_from_key(state)

    assert %ProjectTrustDrawer{status: :never_trusted} =
             ProjectTrustDrawerWorkflow.shown(still_arming)

    refute Consent.trusted?(root, store_path: store)

    # Re-opening only once per {root, digest} (no duplicate popup if dismissed).
    closed = ProjectTrustDrawerWorkflow.close(still_arming)
    assert ProjectTrustDrawerWorkflow.shown(closed) == nil

    deduped = ProjectTrustWorkflow.on_project_activated(closed, root, store_path: store)
    assert ProjectTrustDrawerWorkflow.shown(deduped) == nil

    # Explicit :open clears arming and allows keyboard/click approval.
    reopened = ProjectTrustDrawerWorkflow.open(deduped, root: root, consent_store: store)

    assert %ProjectTrustDrawer{status: :never_trusted} =
             ProjectTrustDrawerWorkflow.shown(reopened)

    # KeyBinding capture resolves `t` via ProjectTrustDrawer input handler.
    list =
      StructuredListBuilder.build_project_trust(ProjectTrustDrawerWorkflow.shown(reopened), true)

    binding = KeyBinding.project([list], ProjectTrustDrawerWorkflow.native_key_policy(), :normal)

    {:key_press, ?t, 0, 1, _offer, captured} =
      KeyBinding.capture_key(
        {:key_press, ?t, 0, 1, list.offer, binding},
        state.interaction.keymap_server
      )

    assert {:command, :trust} = captured.scoped_key

    # Explicit click trusts immediately and closes drawer.
    %SnapshotDrawer{model: %{offer: offer}} = SnapshotDrawer.shown(reopened)
    approved = SnapshotDrawer.click(reopened, offer, "trust_project", 0)
    assert ProjectTrustDrawerWorkflow.shown(approved) == nil
    assert Consent.trusted?(root, store_path: store)
  end

  test "keyboard navigation moves selection and revoke flips drawer back to untrusted",
       %{tmp_dir: _dir} = raw_ctx do
    ctx = Map.merge(raw_ctx, start_editor(""))
    {root, store} = make_untrusted_project(ctx)
    {:ok, _canon, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      ProjectTrustDrawerWorkflow.open(state, root: root, consent_store: store)
    end)

    state = editor_state(ctx)
    initial = ProjectTrustDrawerWorkflow.shown(state)
    assert initial.status == :trusted
    first_selected = initial.selected

    {:handled, moved} = InputHandler.handle_key(state, ?j, 0)
    assert ProjectTrustDrawerWorkflow.shown(moved).selected != first_selected

    {:handled, moved_back} = InputHandler.handle_key(moved, ?k, 0)
    assert ProjectTrustDrawerWorkflow.shown(moved_back).selected == first_selected

    # Pressing `r` revokes trust and updates the open drawer in-place to :never_trusted.
    {:handled, revoked} = InputHandler.handle_key(moved_back, ?r, 0)
    assert %ProjectTrustDrawer{status: :never_trusted} = ProjectTrustDrawerWorkflow.shown(revoked)
    refute Consent.trusted?(root, store_path: store)

    # Pressing `q` closes the drawer cleanly.
    {:handled, closed} = SnapshotDrawerInput.handle_key(revoked, ?q, 0)
    assert ProjectTrustDrawerWorkflow.shown(closed) == nil
    assert Drawers.top(closed.shell_runtime.state.drawers) == nil
  end

  test "headless frontend skips auto drawer without breaking ProjectTrustWorkflow",
       %{tmp_dir: _dir} = raw_ctx do
    ctx = Map.merge(raw_ctx, start_editor(""))
    {root, store} = make_untrusted_project(ctx)
    state = editor_state(ctx)
    refute Capabilities.semantic_ui?(state.frontend.capabilities)

    next = ProjectTrustWorkflow.on_project_activated(state, root, store_path: store)
    assert ProjectTrustDrawerWorkflow.shown(next) == nil
  end

  test "drawer refuses stale approval when project changes on disk after opening and refreshes in place",
       %{tmp_dir: _dir} = raw_ctx do
    ctx = Map.merge(raw_ctx, start_editor(""))
    {root, store} = make_untrusted_project(ctx)

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      ProjectTrustDrawerWorkflow.open(state, root: root, consent_store: store)
    end)

    state = editor_state(ctx)
    initial = ProjectTrustDrawerWorkflow.shown(state)
    assert %ProjectTrustDrawer{status: :never_trusted, digest: old_digest} = initial

    # Tamper with .minga.exs after opening the drawer.
    File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 16\n")

    rejected = ProjectTrustDrawerWorkflow.trust(state)
    refute Consent.trusted?(root, store_path: store)

    refreshed = ProjectTrustDrawerWorkflow.shown(rejected)
    assert %ProjectTrustDrawer{status: :never_trusted, digest: new_digest} = refreshed
    refute new_digest == old_digest

    assert Enum.any?(
             rejected.feedback.notifications.items,
             &(&1.level == :error and &1.title =~ "changed before approval")
           )
  end

  test "drawer approval with isolated consent_store never schedules reload on global Loader",
       %{tmp_dir: _dir} = raw_ctx do
    ctx = Map.merge(raw_ctx, start_editor(""))
    {root, store} = make_untrusted_project(ctx)

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      ProjectTrustDrawerWorkflow.open(state, root: root, consent_store: store)
    end)

    state = editor_state(ctx)
    before_project_config = Minga.Config.Loader.project_config()

    approved = ProjectTrustDrawerWorkflow.trust(state)
    assert ProjectTrustDrawerWorkflow.shown(approved) == nil
    assert Consent.trusted?(root, store_path: store)
    assert approved.shell_runtime.state.notice.message =~ "Trusted project"
    assert Minga.Config.Loader.project_config() == before_project_config
  end

  test "drawer keeps trusted state and reports failure when revoking against an unwritable store",
       %{tmp_dir: _dir} = raw_ctx do
    ctx = Map.merge(raw_ctx, start_editor(""))
    {root, _unused_store} = make_untrusted_project(ctx)
    store_dir = Path.join(ctx.tmp_dir, "drawer_ro_store")
    File.mkdir_p!(store_dir)
    store = Path.join(store_dir, "trusted-projects.json")
    assert {:ok, _canon, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      ProjectTrustDrawerWorkflow.open(state, root: root, consent_store: store)
    end)

    File.chmod!(store_dir, 0o500)
    on_exit(fn -> File.chmod(store_dir, 0o700) end)

    state = editor_state(ctx)
    assert %ProjectTrustDrawer{status: :trusted} = ProjectTrustDrawerWorkflow.shown(state)

    failed = ProjectTrustDrawerWorkflow.revoke(state)
    assert %ProjectTrustDrawer{status: :trusted} = ProjectTrustDrawerWorkflow.shown(failed)
    assert Consent.trusted?(root, store_path: store)

    assert Enum.any?(
             failed.feedback.notifications.items,
             &(&1.level == :error and &1.message =~ "Cannot revoke trust" and
                 &1.message =~ "Project is still trusted")
           )
  end
end
