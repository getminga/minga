defmodule MingaEditor.Commands.Project do
  @moduledoc """
  Project commands: switch project, find file in project, invalidate cache,
  add/remove known projects.
  """

  use MingaEditor.Commands.Provider

  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.FindFileWorkflow
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.PickerUI
  alias MingaEditor.PromptUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.ProjectTrustDrawerWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.UI.Picker.FileSource
  alias Minga.Config
  alias Minga.Mode
  alias Minga.Project
  alias Minga.Project.Consent
  alias Minga.Project.Trust
  alias Minga.UserPaths

  @type state :: EditorState.t()

  @command_specs [
    {:project_find_file, "Find file in project", false},
    {:project_invalidate, "Invalidate project cache", true},
    {:project_close, "Close project", false},
    {:project_add, "Add project", false},
    {:project_new, "New project", false},
    {:project_remove, "Remove project", false},
    {:project_switch, "Switch project", false},
    {:project_recent_files, "Recent files", false},
    {:project_trust, "Inspect project trust", false},
    {:project_trust_force, "Trust current project immediately", false},
    {:project_untrust, "Revoke trust for current project", false}
  ]

  @spec execute(state(), Mode.command()) :: state()

  def execute(state, :project_find_file) do
    case MingaEditor.State.Conversations.focused_id(state) do
      nil ->
        if active_project?(state.interaction.project_server) do
          PickerUI.open(state, FileSource, nil)
        else
          FindFileWorkflow.open(state)
        end

      origin when is_binary(origin) ->
        case FileSource.conversation_context(state, origin) do
          :no_workspace -> FindFileWorkflow.open_filesystem(state, origin)
          context -> PickerUI.open(state, FileSource, context)
        end
    end
  end

  def execute(state, :project_recent_files) do
    PickerUI.open(state, MingaEditor.UI.Picker.RecentFileSource)
  end

  def execute(state, :project_switch) do
    PickerUI.open(state, MingaEditor.UI.Picker.ProjectSource)
  end

  def execute(state, :project_invalidate) do
    Project.invalidate()
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Project file cache invalidated")
  catch
    :exit, _ -> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "No project active")
  end

  def execute(state, :project_close) do
    Project.close(state.interaction.project_server)

    state =
      state
      |> MingaEditor.Commands.FileTree.close()
      |> ProjectTrustDrawerWorkflow.close()
      |> clear_file_tree_root()

    if state.session.session_started? and state.effect_scheduler != nil and
         state.interaction.options_server == Minga.Config.Options and
         state.interaction.config_loader == Minga.Config.Loader and
         Process.whereis(Minga.Config.Loader) != nil do
      BufferManagement.reload_config(state, Minga.Config, [nil])
    else
      state
    end
  end

  def execute(state, :project_trust) do
    root = active_project_root(state)

    if is_binary(root) do
      state = ProjectTrustDrawerWorkflow.open(state, root: root)

      if Capabilities.semantic_ui?(state.frontend.capabilities) do
        state
      else
        NoticeWorkflow.publish(state, trust_status_line(root))
      end
    else
      NoticeWorkflow.publish(state, "No active project")
    end
  end

  def execute(state, :project_trust_force), do: trust_project(state, consent_opts())

  def execute(state, :project_untrust), do: untrust_project(state, consent_opts())

  def execute(state, :project_add) do
    default = project_add_default()
    PromptUI.open(state, MingaEditor.UI.Prompt.ProjectAdd, default: default)
  end

  def execute(state, :project_new) do
    ModalWorkflow.open(state, {:new_project, NewProjectPayload.new()})
  end

  def execute(state, :project_remove) do
    PickerUI.open(state, MingaEditor.UI.Picker.ProjectRemoveSource)
  end

  @typedoc "Options accepted by `trust_project/2` and `untrust_project/2`."
  @type trust_option :: Consent.option() | {:reload?, boolean()}

  @doc "Records explicit trust for the active project using `opts`."
  @spec trust_project(state(), [trust_option()]) :: state()
  def trust_project(state, opts \\ []) when is_list(opts) do
    {reload?, consent_opts} = Keyword.pop(opts, :reload?, true)

    case active_project_root(state) do
      nil ->
        NoticeWorkflow.publish(state, "No active project")

      root ->
        case Consent.trust!(root, consent_opts) do
          {:ok, canonical, _digest} ->
            folder = UserPaths.collapse_home(canonical)

            state
            |> ProjectTrustDrawerWorkflow.close()
            |> maybe_reload_project_config(canonical, reload?, consent_opts)
            |> NoticeWorkflow.publish("Trusted project #{folder}")

          {:error, {:store_error, reason}} ->
            folder = UserPaths.collapse_home(root)

            NoticeWorkflow.publish_failure(
              state,
              "Cannot save trust decision for #{folder}: #{inspect(reason)}"
            )

          {:error, {:stale_digest, _canonical, _digest}} ->
            folder = UserPaths.collapse_home(root)

            NoticeWorkflow.publish_failure(
              state,
              "Project #{folder} changed during approval. Run :trust to inspect it again."
            )

          {:error, reason} ->
            folder = UserPaths.collapse_home(root)

            NoticeWorkflow.publish_failure(
              state,
              "Cannot trust #{folder}: #{Trust.explain(reason, folder)}"
            )
        end
    end
  end

  @doc "Revokes stored trust for the active project using `opts`."
  @spec untrust_project(state(), [trust_option()]) :: state()
  def untrust_project(state, opts \\ []) when is_list(opts) do
    {reload?, consent_opts} = Keyword.pop(opts, :reload?, true)

    case active_project_root(state) do
      nil ->
        NoticeWorkflow.publish(state, "No active project")

      root ->
        folder = UserPaths.collapse_home(root)

        case Consent.untrust!(root, consent_opts) do
          :ok ->
            state
            |> ProjectTrustDrawerWorkflow.close()
            |> maybe_reload_project_config(root, reload?, consent_opts)
            |> NoticeWorkflow.publish("Revoked trust for #{folder}")

          {:error, reason} ->
            publish_revoke_failure(state, root, folder, reason, consent_opts)
        end
    end
  end

  @spec publish_revoke_failure(state(), String.t(), String.t(), term(), [Consent.option()]) ::
          state()
  defp publish_revoke_failure(state, root, folder, reason, consent_opts) do
    status =
      if Consent.trusted?(root, consent_opts),
        do: "Project is still trusted.",
        else: "Project is not trusted."

    NoticeWorkflow.publish_failure(
      state,
      "Cannot revoke trust for #{folder}: #{inspect(reason)}. #{status}"
    )
  end

  @spec active_project?(GenServer.server()) :: boolean()
  defp active_project?(project) do
    Project.root(project) != nil
  catch
    :exit, _ -> false
  end

  @spec clear_file_tree_root(state()) :: state()
  defp clear_file_tree_root(state) do
    file_tree = FileTreeState.set_project_root(state.workspace.file_tree, nil)
    %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}
  end

  @spec active_project_root(state()) :: String.t() | nil
  defp active_project_root(state) do
    SessionState.project_root(state.workspace) || Project.resolve_root()
  end

  @spec consent_opts() :: [Consent.option()]
  defp consent_opts do
    case safe_consent_store() do
      store when is_binary(store) -> [store_path: store]
      nil -> []
    end
  end

  @spec safe_consent_store() :: String.t() | nil
  defp safe_consent_store do
    Config.consent_store()
  catch
    :exit, _ -> nil
  end

  @spec maybe_reload_project_config(state(), String.t() | nil, boolean(), [Consent.option()]) ::
          state()
  defp maybe_reload_project_config(state, target, reload?, consent_opts) do
    isolated_store? = Keyword.has_key?(consent_opts, :store_path)

    if reload? and state.session.session_started? and state.effect_scheduler != nil and
         state.interaction.options_server == Minga.Config.Options and
         state.interaction.config_loader == Minga.Config.Loader and
         Process.whereis(Minga.Config.Loader) != nil and
         (not isolated_store? or safe_consent_store() == Keyword.get(consent_opts, :store_path)) do
      BufferManagement.reload_config(state, Minga.Config, [target])
    else
      state
    end
  end

  @spec trust_status_line(String.t()) :: String.t()
  defp trust_status_line(root) do
    folder = UserPaths.collapse_home(root)

    case Consent.check(root, consent_opts()) do
      {:ok, :empty, _} ->
        "No project-local config or agent files in #{folder}."

      {:ok, :trusted, %{items: items}} ->
        "Project #{folder} is trusted (#{length(items)} items)."

      {:untrusted, :never_trusted, %{items: items}} ->
        "Project #{folder} is untrusted (#{length(items)} items). Run :trust! to allow or press t in the drawer."

      {:untrusted, :changed, %{items: items}} ->
        "Project #{folder} changed since trusted (#{length(items)} items). Run :trust! to allow or press t in the drawer."

      {:error, reason} ->
        "Project #{folder} refused: #{Trust.explain(reason, folder)}"
    end
  end

  @spec project_add_default() :: String.t()
  defp project_add_default do
    case Project.resolve_root() do
      root when is_binary(root) -> UserPaths.collapse_home(root)
      nil -> ""
    end
  end

  commands(@command_specs)
end
