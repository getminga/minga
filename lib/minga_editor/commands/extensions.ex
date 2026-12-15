defmodule MingaEditor.Commands.Extensions do
  @moduledoc """
  Extension management commands: list, update, and inspect extensions.
  """

  use MingaEditor.Commands.Provider

  alias MingaEditor.Commands.Help
  alias MingaEditor.PickerUI
  alias MingaEditor.State, as: EditorState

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
  def list(state), do: PickerUI.open(state, MingaEditor.UI.Picker.ExtensionListSource)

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

  @spec apply_updates(state()) :: state()
  def apply_updates(state) do
    alias MingaEditor.Editing
    apply_updates(state, Editing.mode_state(state))
  end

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

    ms = Editing.mode_state(state)
    update = Enum.at(ms.updates, ms.current)
    details = Updater.details(update.name)
    Minga.Log.info(:editor, details)
    state
  end

  command(:extension_list, "List extensions", requires_buffer: true, execute: &list/1)

  command(:extension_browse_documented, "Browse documented extensions",
    requires_buffer: true,
    execute: &browse_documented/1
  )

  command(:extension_update_all, "Check all extension updates",
    requires_buffer: true,
    execute: &update_all/1
  )

  command(:extension_update, "Update extension", requires_buffer: true, execute: &update/1)

  command(:apply_extension_updates, "Apply extension updates",
    requires_buffer: true,
    execute: &apply_updates/1
  )

  command(:extension_confirm_details, "Extension update details",
    requires_buffer: true,
    execute: &confirm_details/1
  )
end
