defmodule MingaEditor.Shell.Traditional.ProjectTrustWorkflow do
  @moduledoc """
  Coordinates automatic Project Trust prompts across editor startup, config reloads, project switches, and session restores.

  In headless/TUI frontends or when the drawer is already suppressed for the current `{root, digest}` pair, it falls back cleanly to the `*Messages*` status line without stealing focus or repeating prompts.
  """

  alias Minga.Config
  alias Minga.Config.Loader
  alias Minga.Project.Consent
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ProjectTrustDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState

  @doc "Prompts after frontend ready if startup left project config untrusted."
  @spec maybe_prompt_startup(EditorState.t(), keyword()) :: EditorState.t()
  def maybe_prompt_startup(%EditorState{} = state, opts \\ []) do
    case Keyword.get_lazy(opts, :project_config, &safe_project_config/0) do
      {:untrusted, root, _reason} -> maybe_prompt_untrusted(state, root, opts)
      _other -> state
    end
  end

  @doc "Checks project trust after a config reload completed and opens the prompt if the active project is untrusted."
  @spec after_config_reload(EditorState.t(), keyword()) :: EditorState.t()
  def after_config_reload(%EditorState{} = state, opts \\ []) do
    case Keyword.get_lazy(opts, :project_config, &safe_project_config/0) do
      {:untrusted, root, _reason} ->
        maybe_prompt_untrusted(state, root, opts)

      {:loaded, _root, _files, _left_out} ->
        maybe_close_trusted(state)

      _other ->
        state
    end
  end

  @doc "Called when the editor switches into a project directory (file open, picker, launchpad, dropped folder, or move)."
  @spec on_project_activated(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  def on_project_activated(%EditorState{} = state, root, opts \\ []) when is_binary(root) do
    consent_opts = consent_opts(opts)

    case Consent.check(root, consent_opts) do
      {:untrusted, reason, %{sources: %{root: canonical}} = inspection} ->
        unless Keyword.get(opts, :reload_scheduled?, false) do
          Minga.API.message(Loader.project_config_message({:untrusted, canonical, reason}))
        end

        maybe_open_prompt(state, canonical, inspection.digest, opts)

      _other ->
        state
    end
  end

  @doc "Called when a session snapshot is restored for a project."
  @spec on_session_restored(EditorState.t(), String.t() | nil, keyword()) :: EditorState.t()
  def on_session_restored(state, root, opts \\ [])
  def on_session_restored(%EditorState{} = state, nil, _opts), do: state

  def on_session_restored(%EditorState{} = state, root, opts) when is_binary(root) do
    on_project_activated(state, root, opts)
  end

  @spec maybe_prompt_untrusted(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  defp maybe_prompt_untrusted(state, root, opts) do
    consent_opts = consent_opts(opts)

    case Consent.check(root, consent_opts) do
      {:untrusted, _reason, %{sources: %{root: canonical}, digest: digest}} ->
        maybe_open_prompt(state, canonical, digest, opts)

      _other ->
        state
    end
  end

  @spec maybe_open_prompt(EditorState.t(), String.t(), String.t(), keyword()) :: EditorState.t()
  defp maybe_open_prompt(state, canonical, digest, opts) do
    cond do
      not gui_prompt_allowed?(state) ->
        state

      already_prompted?(state, canonical, digest) ->
        state

      true ->
        ProjectTrustDrawerWorkflow.open_auto(state, canonical, opts)
    end
  end

  @spec maybe_close_trusted(EditorState.t()) :: EditorState.t()
  defp maybe_close_trusted(state) do
    case ProjectTrustDrawerWorkflow.shown(state) do
      %{status: status} when status in [:never_trusted, :changed] ->
        ProjectTrustDrawerWorkflow.close(state)

      _other ->
        state
    end
  end

  @spec gui_prompt_allowed?(EditorState.t()) :: boolean()
  defp gui_prompt_allowed?(%EditorState{
         frontend: %{capabilities: caps},
         shell_runtime: %Runtime{state: %TraditionalState{modal: modal}}
       }) do
    Capabilities.semantic_ui?(caps) and modal == :none
  end

  defp gui_prompt_allowed?(_state), do: false

  @spec already_prompted?(EditorState.t(), String.t(), String.t()) :: boolean()
  defp already_prompted?(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}},
         root,
         digest
       ) do
    shell.project_trust_prompted == {root, digest}
  end

  @spec safe_project_config() :: Loader.project_config()
  defp safe_project_config do
    Config.project_config()
  catch
    :exit, _ -> :none
  end

  @spec consent_opts(keyword()) :: [Consent.option()]
  defp consent_opts(opts) do
    case Keyword.get(opts, :store_path) || Keyword.get(opts, :consent_store) ||
           safe_consent_store() do
      path when is_binary(path) -> [store_path: path]
      nil -> []
    end
  end

  @spec safe_consent_store() :: String.t() | nil
  defp safe_consent_store do
    Config.consent_store()
  catch
    :exit, _ -> nil
  end
end
