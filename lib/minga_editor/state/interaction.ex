defmodule MingaEditor.State.Interaction do
  @moduledoc """
  Per-editor input configuration and transient interaction history.

  The value owns editing-model selection, isolated keymap/options services,
  and keystroke history used by input diagnostics.
  """

  alias MingaEditor.Input.Ordered
  alias MingaEditor.KeystrokeHistory
  alias MingaEditor.Quickfix

  @type editing_model :: :vim | :cua
  @type onboarding_save :: %{
          request_id: reference(),
          snapshot: MingaEditor.State.Onboarding.t()
        }
  @type command_findings_request :: %{
          required(:id) => reference(),
          required(:task) => Task.t(),
          required(:editor) => pid(),
          required(:command) => atom(),
          required(:registration) => Minga.Command.Registry.registration_id(),
          required(:pane) => MingaEditor.Window.id() | nil,
          required(:buffer) => pid() | nil,
          required(:revision) => Minga.Buffer.TextSnapshot.identity() | :no_buffer,
          required(:display_name) => String.t(),
          required(:prior_list) => Quickfix.id(),
          required(:focus) => Ordered.focus_stamp(),
          optional(:waiter) => {reference(), pid()} | {reference(), pid(), boolean()} | nil
        }
  @type t :: %__MODULE__{
          editing_model: editing_model(),
          keymap_server: Minga.Keymap.server(),
          command_registry: Minga.Command.Registry.server(),
          config_loader: GenServer.server(),
          options_server: Minga.Config.Options.server(),
          consent_store: String.t() | nil,
          advice_table: atom(),
          project_server: GenServer.server(),
          file_tree_duplicate_backend: MingaEditor.Commands.FileTree.DuplicateBackend.t(),
          file_tree_new_file_backend: MingaEditor.Commands.FileTree.NewFileBackend.t(),
          clipboard_server: GenServer.server(),
          clipboard_paste: MingaEditor.Input.ClipboardPaste.t() | nil,
          parser_query: MingaEditor.Input.ParserQuery.t() | nil,
          ordered_input: Ordered.t(),
          extension_shortcut_prefix: MingaEditor.Input.ExtensionShortcuts.prefix() | nil,
          native_space: MingaEditor.Input.CUA.SpaceLeader.held() | nil,
          generation: non_neg_integer(),
          keystroke_history: KeystrokeHistory.t(),
          queued_input_edit: MingaEditor.Agent.QueuedInputEdit.edit() | nil,
          keep_requests: :gen_server.request_id_collection() | nil,
          review_writers: %{optional(pid() | reference()) => %{pid() => Path.t()}},
          confirmed_saves: %{
            optional(pid()) => MingaEditor.Shell.Traditional.InFileReview.save_state()
          },
          held_review_operations: [{term(), (MingaEditor.State.t() -> MingaEditor.State.t())}],
          review_disk_changes: %{
            optional(reference() | pid()) => [
              {String.t(), MingaEditor.FileWatcherHelpers.change_source()}
            ]
          },
          onboarding_save: onboarding_save() | nil,
          quickfix: Quickfix.t(),
          command_findings: command_findings_request() | nil,
          pending_onboarding_finish: map() | nil,
          pending_data_drops: %{optional(reference()) => MingaEditor.Agent.ImageAttach.attempt()},
          pending_home_drops: %{
            optional(reference()) =>
              {non_neg_integer(), non_neg_integer(),
               MingaEditor.Effects.HomeImageDrop.provenance()}
          }
        }

  defstruct editing_model: :vim,
            keymap_server: Minga.Keymap.Active,
            command_registry: Minga.Command.Registry,
            config_loader: Minga.Config.Loader,
            options_server: Minga.Config.Options,
            consent_store: nil,
            advice_table: Minga.Config.Advice,
            project_server: Minga.Project,
            file_tree_duplicate_backend:
              {MingaEditor.Commands.FileTree.SystemDuplicateBackend, nil},
            file_tree_new_file_backend: MingaEditor.Commands.FileTree.SystemNewFileBackend,
            clipboard_server: Minga.Clipboard,
            clipboard_paste: nil,
            parser_query: nil,
            ordered_input: Ordered.new(),
            extension_shortcut_prefix: nil,
            native_space: nil,
            generation: 0,
            keystroke_history: KeystrokeHistory.new(),
            queued_input_edit: nil,
            keep_requests: nil,
            review_writers: %{},
            confirmed_saves: %{},
            held_review_operations: [],
            review_disk_changes: %{},
            onboarding_save: nil,
            quickfix: %Quickfix{},
            command_findings: nil,
            pending_onboarding_finish: nil,
            pending_data_drops: %{},
            pending_home_drops: %{}

  @doc "True when this editor uses the default global config, options, project, keymap, and command servers."
  @spec global_config_owner?(t()) :: boolean()
  def global_config_owner?(%__MODULE__{} = interaction) do
    interaction.options_server == Minga.Config.Options and
      interaction.config_loader == Minga.Config.Loader and
      interaction.project_server == Minga.Project and
      interaction.keymap_server == Minga.Keymap.Active and
      interaction.command_registry == Minga.Command.Registry
  end

  @doc "Records the first key and focus witness of a pending extension shortcut sequence."
  @spec put_extension_shortcut_prefix(t(), MingaEditor.Input.ExtensionShortcuts.prefix() | nil) ::
          t()
  def put_extension_shortcut_prefix(%__MODULE__{} = interaction, prefix),
    do: %{interaction | extension_shortcut_prefix: prefix}

  @doc "Creates interaction state from startup configuration."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      editing_model: Keyword.get(opts, :editing_model, :vim),
      keymap_server: Keyword.get(opts, :keymap_server, Minga.Keymap.Active),
      command_registry: Keyword.get(opts, :command_registry, Minga.Command.Registry),
      config_loader: Keyword.get(opts, :config_loader, Minga.Config.Loader),
      options_server: Keyword.get(opts, :options_server, Minga.Config.Options),
      consent_store: Keyword.get(opts, :consent_store),
      advice_table: Keyword.get(opts, :advice_table, Minga.Config.Advice),
      project_server: Keyword.get(opts, :project_server, Minga.Project),
      clipboard_server: Keyword.get(opts, :clipboard_server, Minga.Clipboard),
      ordered_input: Ordered.new(),
      file_tree_duplicate_backend:
        Keyword.get(
          opts,
          :file_tree_duplicate_backend,
          {MingaEditor.Commands.FileTree.SystemDuplicateBackend, nil}
        ),
      file_tree_new_file_backend:
        Keyword.get(
          opts,
          :file_tree_new_file_backend,
          MingaEditor.Commands.FileTree.SystemNewFileBackend
        )
    }
  end

  @doc "Installs or clears pending onboarding Finish ownership when Setup is displaced mid-Finish."
  @spec put_pending_onboarding_finish(t(), map() | nil) :: t()
  def put_pending_onboarding_finish(%__MODULE__{} = interaction, pending),
    do: %{interaction | pending_onboarding_finish: pending}

  @doc "Installs or clears the outstanding native paste continuation."
  @spec put_clipboard_paste(t(), MingaEditor.Input.ClipboardPaste.t() | nil) :: t()
  def put_clipboard_paste(%__MODULE__{} = interaction, paste),
    do: %{interaction | clipboard_paste: paste}

  @doc "Installs or clears the outstanding parser continuation."
  @spec put_parser_query(t(), MingaEditor.Input.ParserQuery.t() | nil) :: t()
  def put_parser_query(%__MODULE__{} = interaction, query),
    do: %{interaction | parser_query: query}

  @doc "Installs the Editor's durable input stream."
  @spec put_ordered_input(t(), Ordered.t()) :: t()
  def put_ordered_input(%__MODULE__{} = interaction, order),
    do: %{interaction | ordered_input: order}

  @doc "Records or clears the authority of the current physical native Space press."
  @spec put_native_space(t(), MingaEditor.Input.CUA.SpaceLeader.held() | nil) :: t()
  def put_native_space(%__MODULE__{} = interaction, gesture),
    do: %{interaction | native_space: gesture}

  @doc "Advances the editor-owned clock before dispatching a user interaction."
  @spec admit(t()) :: t()
  def admit(%__MODULE__{generation: generation} = interaction),
    do: %{interaction | generation: generation + 1}

  @doc "Commits keystroke history produced by the input recorder."
  @spec accept_keystroke_history(t(), KeystrokeHistory.t()) :: t()
  def accept_keystroke_history(%__MODULE__{} = interaction, %KeystrokeHistory{} = history),
    do: %{interaction | keystroke_history: history}

  @doc "Installs the sole temporary queued-input editing buffer and its exact target."
  @spec put_queued_input_edit(t(), MingaEditor.Agent.QueuedInputEdit.edit() | nil) :: t()
  def put_queued_input_edit(%__MODULE__{} = interaction, edit),
    do: %{interaction | queued_input_edit: edit}

  @doc "Tracks exact asynchronous file review responses across the editor's tabs."
  @spec put_keep_requests(t(), :gen_server.request_id_collection() | nil) :: t()
  def put_keep_requests(%__MODULE__{} = interaction, requests),
    do: %{interaction | keep_requests: requests}

  @doc "Records or removes the pending confirmed save and its dependent document input."
  @spec put_confirmed_save(
          t(),
          pid(),
          MingaEditor.Shell.Traditional.InFileReview.save_state() | nil
        ) :: t()
  def put_confirmed_save(%__MODULE__{confirmed_saves: saves} = interaction, buffer, entry) do
    saves = if entry, do: Map.put(saves, buffer, entry), else: Map.delete(saves, buffer)
    %{interaction | confirmed_saves: saves}
  end

  @doc "Records the exact files whose review writes the owner may still settle."
  @spec reserve_review_writer(t(), reference() | pid(), %{pid() => Path.t()}) :: t()
  def reserve_review_writer(%__MODULE__{review_writers: writers} = interaction, owner, files),
    do: %{interaction | review_writers: Map.put(writers, owner, files)}

  @doc "Releases only the confirmed review owner and takes its queued disk notifications."
  @spec settle_review_writer(t(), reference() | pid()) :: {list(), t()}
  def settle_review_writer(%__MODULE__{review_writers: writers} = interaction, owner) do
    interaction
    |> Map.put(:review_writers, Map.delete(writers, owner))
    |> take_review_disk_changes(owner)
  end

  @doc "Coalesces repeated operation keys while their review write is held."
  @spec hold_review_operation(t(), term(), (MingaEditor.State.t() -> MingaEditor.State.t())) ::
          t()
  def hold_review_operation(
        %__MODULE__{held_review_operations: operations} = interaction,
        key,
        resume
      ) do
    if List.keymember?(operations, key, 0),
      do: interaction,
      else: %{interaction | held_review_operations: [{key, resume} | operations]}
  end

  @doc "Returns the operations in the order admitted by the Editor."
  @spec take_review_operations(t()) ::
          {[{term(), (MingaEditor.State.t() -> MingaEditor.State.t())}], t()}
  def take_review_operations(%__MODULE__{held_review_operations: operations} = interaction),
    do: {Enum.reverse(operations), %{interaction | held_review_operations: []}}

  @doc "Holds a disk notification until the exact Reject request releases its Buffer."
  @spec defer_review_disk_change(
          t(),
          reference() | pid(),
          String.t(),
          MingaEditor.FileWatcherHelpers.change_source()
        ) :: t()
  def defer_review_disk_change(%__MODULE__{} = interaction, id, path, source) do
    event = {path, source}

    %{
      interaction
      | review_disk_changes:
          Map.update(interaction.review_disk_changes, id, [event], &[event | &1])
    }
  end

  @spec take_review_disk_changes(t(), reference() | pid()) :: {list(), t()}
  defp take_review_disk_changes(%__MODULE__{review_disk_changes: changes} = interaction, id) do
    case Map.pop(changes, id) do
      {nil, _} -> {[], interaction}
      {events, rest} -> {Enum.reverse(events), %{interaction | review_disk_changes: rest}}
    end
  end

  @doc "Records an in-flight onboarding save request and the wizard snapshot it owns."
  @spec start_onboarding_save(t(), reference(), MingaEditor.State.Onboarding.t()) :: t()
  def start_onboarding_save(%__MODULE__{} = interaction, request_id, snapshot)
      when is_reference(request_id) do
    %{interaction | onboarding_save: %{request_id: request_id, snapshot: snapshot}}
  end

  @doc "Returns true when an onboarding Finish save is currently in flight."
  @spec onboarding_save?(t()) :: boolean()
  def onboarding_save?(%__MODULE__{onboarding_save: %{request_id: ref}})
      when is_reference(ref),
      do: true

  def onboarding_save?(%__MODULE__{pending_onboarding_finish: %{ref: ref}})
      when is_reference(ref),
      do: true

  def onboarding_save?(%__MODULE__{}), do: false

  @doc "Consumes the in-flight onboarding save only when its exact request id matches."
  @spec take_onboarding_save(t(), reference()) ::
          {:ok, MingaEditor.State.Onboarding.t(), t()} | :stale
  def take_onboarding_save(
        %__MODULE__{onboarding_save: %{request_id: request_id, snapshot: snapshot}} = interaction,
        request_id
      ) do
    {:ok, snapshot, %{interaction | onboarding_save: nil}}
  end

  def take_onboarding_save(%__MODULE__{}, _request_id), do: :stale

  @doc "Updates the active editing model (`:vim` or `:cua`)."
  @spec put_editing_model(t(), :vim | :cua) :: t()
  def put_editing_model(%__MODULE__{} = interaction, model) when model in [:vim, :cua],
    do: %{interaction | editing_model: model}

  @doc "Installs the editor's shared list of locations without depending on the producing tab."
  @spec put_quickfix(t(), Quickfix.t()) :: t()
  def put_quickfix(%__MODULE__{} = interaction, %Quickfix{} = list),
    do: %{interaction | quickfix: list}

  @doc "Records the newest input command that can publish to Quickfix."
  @spec put_command_findings(t(), command_findings_request() | nil) :: t()
  def put_command_findings(%__MODULE__{} = interaction, request),
    do: %{interaction | command_findings: request}

  @doc "Records an in-flight composer raw image drop whose buffer mark has already been reserved."
  @spec put_pending_data_drop(t(), reference(), MingaEditor.Agent.ImageAttach.attempt()) :: t()
  def put_pending_data_drop(%__MODULE__{pending_data_drops: drops} = interaction, ref, attempt)
      when is_reference(ref),
      do: %{interaction | pending_data_drops: Map.put(drops, ref, attempt)}

  @doc "Takes the pending composer raw image drop attempt for `ref` once preparation finishes."
  @spec take_pending_data_drop(t(), reference()) ::
          {:ok, MingaEditor.Agent.ImageAttach.attempt(), t()} | :none
  def take_pending_data_drop(%__MODULE__{pending_data_drops: drops} = interaction, ref)
      when is_reference(ref) do
    case Map.pop(drops, ref) do
      {nil, _drops} -> :none
      {attempt, rest} -> {:ok, attempt, %{interaction | pending_data_drops: rest}}
    end
  end

  @doc "Records an in-flight Home composer raw image drop awaiting off-Editor preparation."
  @spec put_pending_home_drop(
          t(),
          reference(),
          {non_neg_integer(), non_neg_integer(), MingaEditor.Effects.HomeImageDrop.provenance()}
        ) :: t()
  def put_pending_home_drop(%__MODULE__{pending_home_drops: drops} = interaction, ref, entry)
      when is_reference(ref),
      do: %{interaction | pending_home_drops: Map.put(drops, ref, entry)}

  @doc "Takes the pending Home composer raw image drop entry for `ref` once preparation finishes."
  @spec take_pending_home_drop(t(), reference()) ::
          {:ok,
           {non_neg_integer(), non_neg_integer(), MingaEditor.Effects.HomeImageDrop.provenance()},
           t()}
          | :none
  def take_pending_home_drop(%__MODULE__{pending_home_drops: drops} = interaction, ref)
      when is_reference(ref) do
    case Map.pop(drops, ref) do
      {nil, _drops} -> :none
      {entry, rest} -> {:ok, entry, %{interaction | pending_home_drops: rest}}
    end
  end
end
