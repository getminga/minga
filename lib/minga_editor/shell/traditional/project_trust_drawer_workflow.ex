defmodule MingaEditor.Shell.Traditional.ProjectTrustDrawerWorkflow do
  @moduledoc """
  Opens, updates, and handles actions for the Project Trust bottom drawer (`:trust` / `SPC p t`).

  Uses the shared snapshot drawer slot (`surface_id: :snapshot_drawer`) so both macOS and Linux GTK render the prompt natively with zero custom protocol opcodes.
  """

  @behaviour MingaEditor.Shell.Traditional.SnapshotDrawer

  alias Minga.Config
  alias Minga.Project.Consent
  alias Minga.Project.Trust
  alias Minga.UserPaths
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Session.State, as: SessionWorkspace
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.ProjectTrustDrawer
  alias MingaEditor.Shell.Traditional.SnapshotDrawer
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState

  @arming_ms 300

  @impl true
  @spec input_handler() :: module()
  def input_handler, do: MingaEditor.Input.ProjectTrustDrawer

  @impl true
  @spec native_key_policy() :: MingaEditor.Input.SnapshotDrawer.KeyBinding.policy()
  def native_key_policy, do: {:scoped, MingaEditor.Input.ProjectTrustDrawer}

  @impl true
  @spec project(ProjectTrustDrawer.t(), boolean()) :: Minga.RenderModel.UI.StructuredList.t()
  def project(drawer, focused?), do: StructuredListBuilder.build_project_trust(drawer, focused?)

  @doc "Opens the Project Trust drawer explicitly via command or keybinding, clearing any auto-open arming delay."
  @spec open(EditorState.t(), keyword()) :: EditorState.t()
  def open(%EditorState{} = state, opts \\ []) do
    root = Keyword.get_lazy(opts, :root, fn -> active_project_root(state) end)
    store = Keyword.get_lazy(opts, :consent_store, &active_consent_store/0)

    drawer =
      ProjectTrustDrawer.inspect_root(GroupedDrawer.next_offer(), root, consent_store: store)

    update(state, fn shell ->
      shell
      |> TraditionalState.open_snapshot_drawer(__MODULE__, drawer)
      |> TraditionalState.arm_drawer(nil)
    end)
  end

  @doc "Opens the Project Trust drawer automatically when an untrusted project activates, arming single-letter actions briefly so stray typing cannot approve it."
  @spec open_auto(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  def open_auto(%EditorState{} = state, root, opts \\ []) when is_binary(root) do
    store = Keyword.get_lazy(opts, :consent_store, &active_consent_store/0)

    drawer =
      ProjectTrustDrawer.inspect_root(GroupedDrawer.next_offer(), root, consent_store: store)

    until_ms = now() + @arming_ms

    update(state, fn shell ->
      shell
      |> TraditionalState.open_snapshot_drawer(__MODULE__, drawer)
      |> TraditionalState.arm_drawer(until_ms)
      |> maybe_record_prompted(drawer)
    end)
  end

  @doc "Closes the Project Trust drawer and restores the drawer beneath it."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{} = state), do: SnapshotDrawer.close(state, __MODULE__)

  @doc "Whether the Project Trust drawer is currently on screen and focused."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?({:snapshot, __MODULE__})

  def focused?(%EditorState{}), do: false

  @doc "Returns the visible Project Trust drawer when it is on top of the stack."
  @spec shown(EditorState.t()) :: ProjectTrustDrawer.t() | nil
  def shown(%EditorState{} = state), do: SnapshotDrawer.shown(state, __MODULE__)

  @doc "Moves row selection up or down."
  @spec move(EditorState.t(), :next | :previous) :: EditorState.t()
  def move(%EditorState{} = state, direction) do
    change_shown(state, &ProjectTrustDrawer.move(&1, direction))
  end

  @doc "Approves trust from a keyboard shortcut only after the auto-open arming delay has elapsed."
  @spec trust_from_key(EditorState.t()) :: EditorState.t()
  def trust_from_key(%EditorState{} = state) do
    if arming?(state) do
      state
    else
      trust(state)
    end
  end

  @doc "Trusts the inspected project, closes the drawer, and reloads project configuration."
  @spec trust(EditorState.t()) :: EditorState.t()
  def trust(%EditorState{} = state) do
    case shown(state) do
      %ProjectTrustDrawer{status: status} = drawer when status in [:never_trusted, :changed] ->
        target = drawer.canonical_root || drawer.root
        consent_opts = consent_opts(drawer.consent_store)

        trust_opts =
          if is_binary(drawer.digest),
            do: Keyword.put(consent_opts, :expected_digest, drawer.digest),
            else: consent_opts

        case Consent.trust!(target, trust_opts) do
          {:ok, canonical, _digest} ->
            folder = UserPaths.collapse_home(canonical)

            state
            |> close()
            |> reload_after_trust_change(canonical, drawer.consent_store)
            |> NoticeWorkflow.publish("Trusted project #{folder}")

          {:error, {:stale_digest, _canonical, _current_digest}} ->
            folder = UserPaths.collapse_home(target)

            refreshed =
              ProjectTrustDrawer.inspect_root(
                GroupedDrawer.next_offer(),
                target,
                consent_store: drawer.consent_store
              )

            state
            |> replace(refreshed)
            |> NoticeWorkflow.publish_failure(
              "Project #{folder} changed before approval. Review the updated items and try again."
            )

          {:error, {:too_many_entries, _root, _limit} = reason} ->
            folder = UserPaths.collapse_home(target)

            NoticeWorkflow.publish_failure(
              state,
              "Cannot trust #{folder}: #{Trust.explain(reason, folder)}"
            )

          {:error, {:store_error, reason}} ->
            folder = UserPaths.collapse_home(target)

            NoticeWorkflow.publish_failure(
              state,
              "Cannot save trust decision for #{folder}: #{inspect(reason)}"
            )

          {:error, reason} ->
            folder = UserPaths.collapse_home(target)

            NoticeWorkflow.publish_failure(
              state,
              "Cannot trust #{folder}: #{Trust.explain(reason, folder)}"
            )
        end

      _other ->
        state
    end
  end

  @doc "Revokes trust for the inspected project, refreshes the drawer, and reloads config back to global defaults."
  @spec revoke(EditorState.t()) :: EditorState.t()
  def revoke(%EditorState{} = state) do
    case shown(state) do
      %ProjectTrustDrawer{status: :trusted} = drawer ->
        target = drawer.canonical_root || drawer.root
        consent_opts = consent_opts(drawer.consent_store)
        folder = UserPaths.collapse_home(target)

        case Consent.untrust!(target, consent_opts) do
          :ok ->
            refreshed =
              ProjectTrustDrawer.inspect_root(
                GroupedDrawer.next_offer(),
                target,
                consent_store: drawer.consent_store
              )

            state
            |> replace(refreshed)
            |> reload_after_trust_change(target, drawer.consent_store)
            |> NoticeWorkflow.publish("Revoked trust for #{folder}")

          {:error, reason} ->
            publish_revoke_failure(state, target, folder, reason, consent_opts)
        end

      _other ->
        state
    end
  end

  @spec publish_revoke_failure(
          EditorState.t(),
          String.t(),
          String.t(),
          term(),
          [Consent.option()]
        ) :: EditorState.t()
  defp publish_revoke_failure(state, target, folder, reason, consent_opts) do
    status =
      if Consent.trusted?(target, consent_opts),
        do: "Project is still trusted.",
        else: "Project is not trusted."

    NoticeWorkflow.publish_failure(
      state,
      "Cannot revoke trust for #{folder}: #{inspect(reason)}. #{status}"
    )
  end

  @impl true
  @spec click(EditorState.t(), String.t(), non_neg_integer()) :: EditorState.t()
  def click(state, "trust_project", 0), do: trust(state)
  def click(state, "revoke_trust", 0), do: revoke(state)
  def click(state, "close", 0), do: close(state)

  def click(state, "visit", row_id) when row_id > 0 do
    change_shown(state, &ProjectTrustDrawer.select_id(&1, row_id))
  end

  def click(state, _action, _row_id), do: state

  @spec active_project_root(EditorState.t()) :: String.t() | nil
  defp active_project_root(state) do
    SessionWorkspace.project_root(state.workspace) || Minga.Project.resolve_root()
  end

  @spec active_consent_store() :: String.t() | nil
  defp active_consent_store do
    Config.consent_store()
  catch
    :exit, _ -> nil
  end

  @spec consent_opts(String.t() | nil) :: [Consent.option()]
  defp consent_opts(nil), do: []
  defp consent_opts(store) when is_binary(store), do: [store_path: store]

  @spec maybe_record_prompted(TraditionalState.t(), ProjectTrustDrawer.t()) ::
          TraditionalState.t()
  defp maybe_record_prompted(shell, %ProjectTrustDrawer{
         canonical_root: root,
         digest: digest
       })
       when is_binary(root) and is_binary(digest) do
    TraditionalState.record_project_trust_prompted(shell, {root, digest})
  end

  defp maybe_record_prompted(shell, _drawer), do: shell

  @spec reload_after_trust_change(EditorState.t(), String.t() | nil, String.t() | nil) ::
          EditorState.t()
  defp reload_after_trust_change(state, target, consent_store) do
    store_matches? = is_nil(consent_store) or active_consent_store() == consent_store

    if store_matches? and state.session.session_started? and state.effect_scheduler != nil and
         state.interaction.options_server == Minga.Config.Options and
         state.interaction.config_loader == Minga.Config.Loader and
         Process.whereis(Minga.Config.Loader) != nil do
      BufferManagement.reload_config(state, Minga.Config, [target])
    else
      state
    end
  end

  @spec arming?(EditorState.t()) :: boolean()
  defp arming?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}) do
    shell |> TraditionalState.drawers() |> Drawers.arming?(now())
  end

  defp arming?(_state), do: false

  @spec now() :: integer()
  defp now, do: System.monotonic_time(:millisecond)

  @spec change_shown(EditorState.t(), (ProjectTrustDrawer.t() -> ProjectTrustDrawer.t())) ::
          EditorState.t()
  defp change_shown(state, fun) do
    case shown(state) do
      nil -> state
      drawer -> replace(state, fun.(drawer))
    end
  end

  @spec replace(EditorState.t(), ProjectTrustDrawer.t()) :: EditorState.t()
  defp replace(state, drawer),
    do: update(state, &TraditionalState.update_snapshot_drawer(&1, __MODULE__, drawer))

  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(state, fun), do: GroupedDrawer.update_traditional_state(state, fun)
end
