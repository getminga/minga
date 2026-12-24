defmodule MingaEditor.Effects.OnboardingSave do
  @moduledoc """
  Generation-owned typed effect for coordinated onboarding persistence (`config.exs` + `gui_settings.exs`).

  Runs off the Editor GenServer on a single bounded `Policy.fifo(0)` resource so slow disk I/O or `Writer` waits never freeze input or rendering and duplicate Finish actions are rejected while one save is running. Before deciding whether to roll back `config.exs` after an ambiguous settings-writer exit, verifies whether `gui_settings.exs` actually committed on disk.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Writer
  alias Minga.Core.FileIdentity
  alias Minga.Project.WriteTarget
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Onboarding

  @resource {:onboarding, :save}

  @enforce_keys [:config_path, :gui_settings_path, :draft, :writer_server]
  defstruct [:config_path, :gui_settings_path, :draft, :writer_server]

  @type t :: %__MODULE__{
          config_path: String.t(),
          gui_settings_path: String.t(),
          draft: OnboardingWriter.options_map(),
          writer_server: GenServer.server()
        }

  @doc "Builds a scheduler request on the single bounded onboarding-save resource."
  @spec request(
          String.t(),
          String.t(),
          OnboardingWriter.options_map(),
          GenServer.server()
        ) :: Request.t()
  def request(config_path, gui_settings_path, draft, writer_server \\ Writer)
      when is_binary(config_path) and is_binary(gui_settings_path) and is_map(draft) do
    effect = %__MODULE__{
      config_path: config_path,
      gui_settings_path: gui_settings_path,
      draft: draft,
      writer_server: writer_server
    }

    Request.new(effect, @resource, Policy.fifo(0))
  end

  @impl true
  @spec run(t()) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  def run(%__MODULE__{
        config_path: config_path,
        gui_settings_path: gui_settings_path,
        draft: draft,
        writer_server: writer_server
      }) do
    keys = OnboardingWriter.managed_keys()

    with {:ok, gui_target_info} <- preflight_gui_settings(writer_server, keys, gui_settings_path),
         {:ok, config_target_info, snapshot} <- snapshot_config(config_path),
         :ok <- reject_shared_target(config_target_info, gui_target_info, gui_settings_path) do
      pre_clear_stamp =
        if gui_target_info.exists?, do: WriteTarget.regular_stamp(gui_target_info.stat)

      commit_with_rollback(
        config_path,
        snapshot,
        draft,
        writer_server,
        gui_settings_path,
        gui_target_info,
        pre_clear_stamp,
        keys
      )
    end
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(
        %EditorState{
          shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
        } = state,
        %Outcome{
          request: %Request{effect: %__MODULE__{draft: draft}},
          value: {:completed, :committed}
        } =
          outcome
      ) do
    next_state =
      state
      |> OnboardingCommands.apply_committed_draft(draft)
      |> ModalWorkflow.transition({:onboarding, Onboarding.clear_save_error(onb)})
      |> ModalWorkflow.close()

    {next_state, outcome}
  end

  def apply(
        %EditorState{
          shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
        } = state,
        %Outcome{value: {:failed, {:save_error, message}}} = outcome
      )
      when is_binary(message) do
    next_state =
      ModalWorkflow.transition(state, {:onboarding, Onboarding.finish_save_error(onb, message)})

    {next_state, outcome}
  end

  def apply(
        %EditorState{
          shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
        } = state,
        %Outcome{
          request: %Request{effect: %__MODULE__{config_path: config_path}},
          value: {:failed, reason}
        } =
          outcome
      ) do
    message = OnboardingWriter.format_error(config_path, reason)

    next_state =
      ModalWorkflow.transition(state, {:onboarding, Onboarding.finish_save_error(onb, message)})

    {next_state, outcome}
  end

  def apply(
        %EditorState{
          shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
        } = state,
        %Outcome{value: {:canceled, _reason}} = outcome
      ) do
    next_state =
      ModalWorkflow.transition(state, {:onboarding, Onboarding.clear_saving(onb)})

    {next_state, outcome}
  end

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {status, _payload}})
      when status in [:completed, :failed, :canceled],
      do: true

  def render?(%Outcome{}), do: false

  # ── Persistence steps ──────────────────────────────────────────────────────

  @spec preflight_gui_settings(
          GenServer.server(),
          [OnboardingWriter.managed_key()],
          String.t()
        ) :: {:ok, Writer.target_info()} | {:error, {:save_error, String.t()}}
  defp preflight_gui_settings(writer_server, keys, gui_settings_path) do
    case Writer.preflight_clear(writer_server, keys, gui_settings_path) do
      {:ok, target_info} ->
        {:ok, target_info}

      {:error, reason} ->
        {:error, {:save_error, OnboardingWriter.format_error(gui_settings_path, reason)}}
    end
  end

  @spec snapshot_config(String.t()) ::
          {:ok, Writer.target_info(), OnboardingWriter.snapshot()}
          | {:error, {:save_error, String.t()}}
  defp snapshot_config(config_path) do
    case OnboardingWriter.snapshot_with_target(config_path) do
      {:ok, target_info, snapshot} ->
        {:ok, target_info, snapshot}

      {:error, reason} ->
        {:error, {:save_error, OnboardingWriter.format_error(config_path, reason)}}
    end
  end

  @spec reject_shared_target(Writer.target_info(), Writer.target_info(), String.t()) ::
          :ok | {:error, {:save_error, String.t()}}
  defp reject_shared_target(config_info, gui_info, gui_settings_path) do
    same_path? = config_info.target_path == gui_info.target_path

    same_inode? =
      config_info.exists? and gui_info.exists? and
        FileIdentity.from_stat(config_info.stat) == FileIdentity.from_stat(gui_info.stat)

    if same_path? or same_inode? do
      {:error,
       {:save_error, OnboardingWriter.format_error(gui_settings_path, :shared_config_target)}}
    else
      :ok
    end
  end

  @spec commit_with_rollback(
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.options_map(),
          GenServer.server(),
          String.t(),
          Writer.target_info(),
          WriteTarget.stamp() | nil,
          [OnboardingWriter.managed_key()]
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp commit_with_rollback(
         config_path,
         snapshot,
         draft,
         writer_server,
         gui_settings_path,
         gui_target_info,
         pre_clear_stamp,
         keys
       ) do
    case OnboardingWriter.write_with_receipt(draft,
           path: config_path,
           mode: :managed,
           expected_snapshot: snapshot
         ) do
      {:error, reason} ->
        {:error, {:save_error, OnboardingWriter.format_error(config_path, reason)}}

      {:ok, receipt} ->
        clear_settings_or_rollback(
          config_path,
          snapshot,
          receipt,
          writer_server,
          gui_settings_path,
          gui_target_info,
          pre_clear_stamp,
          keys
        )
    end
  end

  @spec clear_settings_or_rollback(
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          GenServer.server(),
          String.t(),
          Writer.target_info(),
          WriteTarget.stamp() | nil,
          [OnboardingWriter.managed_key()]
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp clear_settings_or_rollback(
         config_path,
         snapshot,
         receipt,
         writer_server,
         gui_settings_path,
         gui_target_info,
         pre_clear_stamp,
         keys
       ) do
    case Writer.clear_options(writer_server, keys, expected_target: gui_target_info) do
      :ok ->
        {:ok, :committed}

      {:error, reason} ->
        handle_clear_failure(
          reason,
          config_path,
          snapshot,
          receipt,
          gui_settings_path,
          gui_target_info,
          pre_clear_stamp,
          keys
        )
    end
  end

  @spec handle_clear_failure(
          term(),
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          String.t(),
          Writer.target_info(),
          WriteTarget.stamp() | nil,
          [OnboardingWriter.managed_key()]
        ) :: {:ok, :committed} | {:error, {:save_error, String.t()}}
  defp handle_clear_failure(
         reason,
         config_path,
         snapshot,
         receipt,
         gui_settings_path,
         gui_target_info,
         pre_clear_stamp,
         keys
       ) do
    if ambiguous_clear_error?(reason) do
      case Writer.verify_cleared_overlay(gui_target_info.target_path, pre_clear_stamp, keys) do
        :committed ->
          {:ok, :committed}

        :not_committed ->
          rollback_config(config_path, snapshot, receipt, gui_settings_path, reason)

        :ambiguous ->
          {:error,
           {:save_error,
            OnboardingWriter.format_ambiguous_settings_error(
              config_path,
              gui_settings_path,
              reason
            )}}
      end
    else
      rollback_config(config_path, snapshot, receipt, gui_settings_path, reason)
    end
  end

  @spec ambiguous_clear_error?(term()) :: boolean()
  defp ambiguous_clear_error?(:write_outcome_unconfirmed), do: true
  defp ambiguous_clear_error?(:noproc), do: true
  defp ambiguous_clear_error?({:writer_exited, _reason}), do: true
  defp ambiguous_clear_error?(_reason), do: false

  @spec rollback_config(
          String.t(),
          OnboardingWriter.snapshot(),
          OnboardingWriter.write_receipt() | nil,
          String.t(),
          term()
        ) :: {:error, {:save_error, String.t()}}
  defp rollback_config(config_path, snapshot, receipt, gui_settings_path, clear_reason) do
    case OnboardingWriter.restore(config_path, snapshot, expected_receipt: receipt) do
      :ok ->
        {:error, {:save_error, OnboardingWriter.format_error(gui_settings_path, clear_reason)}}

      {:error, rollback_reason} ->
        Minga.Log.warning(
          :config,
          "Failed to roll back #{config_path} after gui_settings clear failure: #{inspect(rollback_reason)}"
        )

        {:error,
         {:save_error,
          OnboardingWriter.format_rollback_error(
            config_path,
            snapshot,
            rollback_reason,
            gui_settings_path,
            clear_reason
          )}}
    end
  end
end
