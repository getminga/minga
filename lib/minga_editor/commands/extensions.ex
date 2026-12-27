defmodule MingaEditor.Commands.Extensions do
  @moduledoc """
  Extension management commands: list, update, and inspect extensions.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Extension.BackgroundInstall
  alias Minga.Mode.ExtensionConfirmState
  alias MingaEditor.Commands.Help
  alias MingaEditor.FocusOwner
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.Input.Ordered
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Session

  @typedoc "Internal editor state."
  @type state :: EditorState.t()

  @configuration Path.expand("../../../docs/CONFIGURATION.md", __DIR__)
  @external_resource @configuration
  @discovery_content (
                       documentation = File.read!(@configuration)

                       [_, optional, _] =
                         String.split(documentation, [
                           "### Optional extensions\n",
                           "### Writing an extension\n"
                         ])

                       [_, loading, _] =
                         String.split(documentation, [
                           "### Loading extensions\n",
                           "### Local path extensions\n"
                         ])

                       [loading_intro, _syntax_examples] =
                         String.split(loading, "\n```elixir\n", parts: 2)

                       "# Optional extensions\n" <>
                         optional <> "## Loading extensions\n" <> loading_intro
                     )

  @spec browse_documented(state()) :: state()
  def browse_documented(state),
    do: Help.show_in_help_buffer(state, @discovery_content, filetype: :markdown)

  @spec list(state()) :: state()
  def list(state), do: MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow.open(state)

  @doc """
  Runs one failed extension's background install again. Its failure card closes, the modeline counts it again, and its row in the extensions list goes back to Waiting. Another failure brings the card back with its count raised.
  """
  @spec retry_install(state(), atom()) :: state()
  def retry_install(state, name) when is_atom(name) do
    {_result, state} = request_retry(state, name)
    state
  end

  @doc "Retries `name`'s failed install and says whether the installer started it over, telling you why when it did not."
  @spec request_retry(state(), atom()) :: {:ok | :error, state()}
  def request_retry(state, name) when is_atom(name) do
    case installer_call(state, &BackgroundInstall.retry(&1, name)) do
      :ok ->
        {:ok, Notifications.retire_extension_install_failure(state, name)}

      {:error, :not_failed} ->
        {:error, NoticeWorkflow.publish(state, "#{name} is not waiting for a retry")}

      :not_running ->
        {:error, NoticeWorkflow.publish(state, "Extension installs are not running")}
    end
  end

  @doc "Opens Show output: the bottom drawer with the extension's installer output, live while it runs."
  @spec show_install_output(state(), atom()) :: state()
  def show_install_output(state, name) when is_atom(name),
    do: MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow.open(state, name)

  # The installer answers at once: retry only queues the install, and the output buffer already exists.
  @spec installer_call(state(), (GenServer.server() -> result)) :: result | :not_running
        when result: term()
  defp installer_call(state, call) do
    call.(state.extension_surfaces.extension_installer)
  catch
    :exit, _not_running -> :not_running
  end

  @spec update_all(state()) :: state()
  def update_all(state) do
    alias Minga.Extension.Updater

    Task.start(fn -> Updater.check_all() end)

    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "Checking for extension updates..."
    )
  end

  @spec update(state()) :: state()
  def update(state) do
    PickerUI.open(state, MingaEditor.UI.Picker.ExtensionSource)
  end

  @doc "Starts an asynchronous update check for a single installed extension."
  @spec check_single_update(state(), atom()) :: state()
  def check_single_update(state, name) when is_atom(name) do
    alias Minga.Extension.Updater

    Task.start(fn -> Updater.check_single(name) end)
    NoticeWorkflow.publish(state, "Checking #{name} for updates...")
  end

  @doc "Queues an update check result, opening confirmation only if it can take focus."
  @spec offer_updates(state(), [ExtensionConfirmState.update_entry()]) :: state()
  def offer_updates(%EditorState{} = state, updates) do
    %{state | session: Session.offer_extension_updates(state.session, updates)}
    |> resume_update_confirmation()
  end

  @doc "Presents pending extension updates at a resting Normal input boundary."
  @spec resume_update_confirmation(state()) :: state()
  def resume_update_confirmation(
        %EditorState{
          session: %{
            application_quit: :idle,
            pending_quit: nil,
            pending_extension_updates: [_ | _]
          },
          shell_runtime: %{state: %{modal: :none, whichkey: %{node: nil}, act_menu: nil}},
          workspace: %{editing: %{mode: :normal, mode_state: %Minga.Mode.State{count: nil}}}
        } = state
      ) do
    if Ordered.idle?(state) and not Minga.Editing.key_sequence_pending?(state) and
         FocusOwner.document_keyboard?(state),
       do: EditorState.enter_extension_confirmation(state),
       else: state
  end

  def resume_update_confirmation(%EditorState{} = state), do: state

  @doc "Applies user-accepted extension updates from an explicit confirmation state."
  @spec apply_updates(state(), Minga.Mode.ExtensionConfirmState.t()) :: state()
  def apply_updates(state, %Minga.Mode.ExtensionConfirmState{} = ms) do
    alias Minga.Extension.Updater

    Task.start(fn -> Updater.apply_accepted(ms) end)

    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Applying extension updates...")
  end

  @doc "Stages all updates announced by the background extension update notification."
  @spec apply_notified_updates(state(), [Minga.Mode.ExtensionConfirmState.update_entry()]) ::
          state()
  def apply_notified_updates(state, updates) when is_list(updates) do
    alias Minga.Extension.Updater
    alias Minga.Mode.ExtensionConfirmState

    ms = %ExtensionConfirmState{
      updates: updates,
      accepted: Enum.to_list(0..(length(updates) - 1))
    }

    Task.start(fn -> Updater.apply_accepted(ms) end)

    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "Staging extension updates; restart Minga to activate."
    )
  end

  @spec confirm_details(state()) :: state()
  def confirm_details(state) do
    alias MingaEditor.Editing
    alias Minga.Extension.Updater

    case Editing.mode_state(state) do
      %Minga.Mode.ExtensionConfirmState{updates: updates, current: current} ->
        case Enum.at(updates, current) do
          %{name: name} ->
            details = Updater.details(name)
            Minga.Log.info(:editor, details)
            state

          _ ->
            state
        end

      _other_mode ->
        state
    end
  end

  command(:extension_list, "List extensions", requires_buffer: false, execute: &list/1)

  command(:extension_browse_documented, "Browse documented extensions",
    requires_buffer: false,
    execute: &browse_documented/1
  )

  command(:extension_update_all, "Check all extension updates",
    requires_buffer: false,
    execute: &update_all/1
  )

  command(:extension_update, "Update extension", requires_buffer: false, execute: &update/1)
end
