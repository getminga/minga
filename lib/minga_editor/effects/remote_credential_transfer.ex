defmodule MingaEditor.Effects.RemoteCredentialTransfer do
  @moduledoc "Scheduled effect that runs SSH host verification, preflight, explicit credential transfer, and removal off the Editor mailbox without carrying secrets."

  @behaviour MingaEditor.Effect

  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Remote.Operation
  alias Minga.Remote.CredentialTransfer
  alias Minga.Remote.CredentialTransfer.Plan
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Prompt.RemoteCredentialConfirm

  @type operation ::
          {:prepare, :send | :remove, String.t(), String.t()}
          | {:execute, Plan.t()}

  @enforce_keys [:operation]
  defstruct [:operation, opts: [], transfer_module: CredentialTransfer]

  @type t :: %__MODULE__{
          operation: operation(),
          opts: keyword(),
          transfer_module: module()
        }

  @request_timeout_ms 45_000

  @doc "Schedules preflight verification before asking the user to confirm sending or removing `provider` on `server_name`."
  @spec prepare(EditorState.t(), :send | :remove, String.t(), String.t(), keyword()) ::
          EditorState.t()
  def prepare(%EditorState{} = state, action, server_name, provider, opts \\ [])
      when action in [:send, :remove] and is_binary(server_name) and is_binary(provider) and
             is_list(opts) do
    verb = if action == :send, do: "sending", else: "removing"

    dispatch(
      state,
      {:prepare, action, server_name, provider},
      {:remote_credential_prepare, action, server_name, provider},
      "Verifying #{server_name} before #{verb} #{provider} credentials…",
      opts
    )
  end

  @doc "Schedules execution of a fully confirmed `%Plan{}`."
  @spec execute(EditorState.t(), Plan.t(), keyword()) :: EditorState.t()
  def execute(%EditorState{} = state, %Plan{} = plan, opts \\ []) when is_list(opts) do
    notice =
      if plan.action == :send,
        do: "Sending #{plan.label} credential to #{plan.host_trust.server_name}…",
        else: "Removing stored #{plan.label} credential from #{plan.host_trust.server_name}…"

    dispatch(
      state,
      {:execute, plan},
      {:remote_credential_execute, plan.action, plan.host_trust.server_name, plan.provider},
      notice,
      opts
    )
  end

  @impl true
  @spec run(t()) :: {:ok, term()} | {:error, term()}
  def run(%__MODULE__{opts: opts} = effect) do
    if opts[:destination] && ConnectionManager.offered?(opts[:destination]),
      do: transfer(effect),
      else: {:error, :destination_changed}
  end

  defp transfer(%__MODULE__{
         operation: {:prepare, :send, server, provider},
         opts: opts,
         transfer_module: mod
       }),
       do: mod.prepare(server, provider, opts)

  defp transfer(%__MODULE__{
         operation: {:prepare, :remove, server, provider},
         opts: opts,
         transfer_module: mod
       }),
       do: mod.prepare_removal(server, provider, opts)

  defp transfer(%__MODULE__{
         operation: {:execute, %Plan{} = plan},
         opts: opts,
         transfer_module: mod
       }),
       do: mod.execute(plan, opts)

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{request: %Request{effect: %__MODULE__{} = effect}, value: value} = outcome
      ) do
    Operation.finish_effect(state, outcome, fn current ->
      if match?({:prepare, _, _, _}, effect.operation) and
           (current.session.pending_quit != nil or current.shell_runtime.state.modal != :none),
         do: current,
         else: apply_outcome(current, effect, value)
    end)
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{}), do: true

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec dispatch(EditorState.t(), operation(), term(), String.t(), keyword()) :: EditorState.t()
  defp dispatch(%EditorState{effect_scheduler: nil} = state, _op, _resource, _notice, _opts) do
    NoticeWorkflow.publish(state, "Remote credential transfer is unavailable in this session.")
  end

  defp dispatch(%EditorState{} = state, operation, resource, notice, opts) do
    {mod, transfer_opts} = Keyword.pop(opts, :transfer_module, CredentialTransfer)
    server = elem(resource, 2)

    row =
      Keyword.get_lazy(transfer_opts, :destination, fn ->
        Enum.find(ConnectionManager.destinations(state.remote.manager), &(&1.name == server))
      end)

    effect = %__MODULE__{
      operation: operation,
      opts: Keyword.put(transfer_opts, :destination, row),
      transfer_module: mod
    }

    with %{name: ^server} <- row,
         true <- ConnectionManager.offered?(row),
         req = transfer_request(effect, resource, row),
         {:ok, _, _} <- EffectScheduler.schedule(state.effect_scheduler, req) do
      state |> Operation.track_effect(req, row) |> NoticeWorkflow.publish(notice)
    else
      _ ->
        NoticeWorkflow.publish_failure(
          state,
          "Check the destination in Remote Hosts before trying again."
        )
    end
  catch
    :exit, _reason ->
      NoticeWorkflow.publish(state, "Remote credential transfer scheduler is unavailable.")
  end

  defp transfer_request(%{operation: {:prepare, _, _, _}} = effect, _, row),
    do:
      Request.new(effect, :remote_credential_prepare, Policy.latest_wins(),
        timeout_ms: @request_timeout_ms
      )
      |> Request.remote(row.node)

  defp transfer_request(effect, {:remote_credential_execute, _, name, provider}, row),
    do:
      Request.new(effect, {:remote_credential_execute, name, provider}, Policy.fifo(0),
        timeout_ms: @request_timeout_ms
      )
      |> Request.remote(row.node)

  @spec apply_outcome(EditorState.t(), t(), Outcome.value()) :: EditorState.t()
  defp apply_outcome(
         state,
         %__MODULE__{operation: {:prepare, :remove, _, _}},
         {:completed,
          %Plan{action: :remove, existing_in_file?: false, daemon_status: :path_mismatch} = plan}
       ) do
    NoticeWorkflow.publish(
      state,
      "No stored #{plan.label} credential was found in #{plan.remote_config_dir}/credentials.json on #{plan.host_trust.server_name}, but the running daemon reads a different config directory. Remove the key directly on #{plan.host_trust.server_name} in the daemon's credentials.json (or its service environment) and rotate or revoke it with the provider if needed."
    )
  end

  defp apply_outcome(
         state,
         %__MODULE__{operation: {:prepare, :remove, _, _}},
         {:completed,
          %Plan{action: :remove, existing_in_file?: false, daemon_status: :configured_env} = plan}
       ) do
    NoticeWorkflow.publish(
      state,
      "No stored #{plan.label} credential was found in credentials.json on #{plan.host_trust.server_name}, but an environment variable on that host still configures #{plan.label}. Remove it directly from the service environment on #{plan.host_trust.server_name}."
    )
  end

  defp apply_outcome(
         state,
         %__MODULE__{operation: {:prepare, :remove, _, _}},
         {:completed, %Plan{action: :remove, existing_in_file?: false} = plan}
       ) do
    NoticeWorkflow.publish(
      state,
      "No stored #{plan.label} credential was found in #{plan.remote_config_dir}/credentials.json on #{plan.host_trust.server_name}."
    )
  end

  defp apply_outcome(
         state,
         %__MODULE__{operation: {:prepare, _, _, _}, opts: opts, transfer_module: mod},
         {:completed, %Plan{} = plan}
       ) do
    Enum.each(Plan.summary_lines(plan), &safe_api_message/1)

    PromptUI.open(state, RemoteCredentialConfirm,
      kind: :review_confirm,
      label: RemoteCredentialConfirm.label(plan),
      context: %{plan: plan, transfer_opts: Keyword.put(opts, :transfer_module, mod)}
    )
  end

  defp apply_outcome(
         state,
         %__MODULE__{operation: {:execute, _}},
         {:completed, outcome}
       )
       when is_map(outcome) do
    message = CredentialTransfer.format_result(outcome)
    safe_api_message(message)
    NoticeWorkflow.publish(state, message)
  end

  defp apply_outcome(state, _effect, {:failed, reason}) do
    message = CredentialTransfer.format_error(reason)
    safe_api_message(message)
    NoticeWorkflow.publish(state, message)
  end

  defp apply_outcome(state, _effect, _other), do: state

  @spec safe_api_message(String.t()) :: :ok
  defp safe_api_message(message) when is_binary(message) do
    Minga.API.message(message)
  catch
    :exit, _reason -> :ok
  end
end
