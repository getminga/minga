defmodule MingaEditor.Extension.AsyncJob do
  @moduledoc """
  Proposes supervised background work for an extension without starting it immediately.

  Return `{:schedule, state, job}` from an extension command or editor event callback (including `:editor_action` and `:buffer_saved`) to submit the proposal. Workers receive immutable data arguments rather than editor state. Completions are discarded when the source activation is gone or when the captured scope has changed, invoking optional `on_stale/3` when exported and the activation is still live.

  See the [async jobs guide](https://github.com/getminga/minga/blob/main/docs/EXTENSION_API.md#async-jobs) for proposing work and handling completion.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Extension.CallbackInvoker
  alias Minga.Extension.CodeLease
  alias Minga.Extension.InvocationContext
  alias Minga.Extension.Publication
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.AsyncJob.Handler
  alias MingaEditor.Extension.{EditorAPI, Sidebar}
  alias MingaEditor.Shell
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.FileTree

  @default_timeout_ms 30_000
  @max_timeout_ms 300_000
  @default_busy_message "Job is already running"

  @enforce_keys [
    :source,
    :activation,
    :admission,
    :key,
    :handler,
    :args,
    :policy,
    :scope,
    :timeout_ms,
    :busy_message,
    :origin
  ]
  defstruct [
    :source,
    :activation,
    :key,
    :handler,
    :args,
    :policy,
    :scope,
    :timeout_ms,
    :busy_message,
    :origin,
    :admission,
    panel: nil,
    activity: nil
  ]

  @type scope :: :none | :workspace | :active_buffer | :active_path_or_workspace
  @type policy :: :single_flight | {:fifo, 0..64} | :latest_wins | {:coalescing, 1..64}
  @type propose_opt ::
          {:key, term()}
          | {:policy, policy()}
          | {:scope, scope()}
          | {:timeout_ms, pos_integer()}
          | {:busy_message, String.t()}
          | {:activity, atom()}
  @type result ::
          {:ok, t()} | {:error, :source_unavailable | :invalid_arguments | :invalid_options}

  @opaque t :: %__MODULE__{
            source: CallbackInvoker.source(),
            activation: CodeLease.activation(),
            key: term(),
            handler: module(),
            args: term(),
            policy: Policy.t(),
            scope: scope(),
            timeout_ms: pos_integer(),
            busy_message: String.t(),
            origin: term(),
            admission: pid(),
            panel: InvocationContext.panel_scope() | nil,
            activity: atom() | nil
          }

  @doc "Proposes background work with immutable data arguments and explicit scope and policy."
  @spec propose(EditorAPI.state(), module(), term(), [propose_opt()]) :: result()
  def propose(%EditorState{} = state, handler, args, opts \\ [])
      when is_atom(handler) and is_list(opts) do
    key = Keyword.get(opts, :key, handler)

    with :ok <- validate_data(args),
         :ok <- validate_data(key),
         {:ok, policy} <- normalize_policy(Keyword.get(opts, :policy, :single_flight)),
         {:ok, scope} <- normalize_scope(Keyword.get(opts, :scope, :workspace)),
         {:ok, timeout_ms} <-
           normalize_timeout(Keyword.get(opts, :timeout_ms, @default_timeout_ms)),
         {:ok, busy_message} <-
           normalize_busy_message(Keyword.get(opts, :busy_message, @default_busy_message)),
         {:ok, activity} <- normalize_activity(Keyword.get(opts, :activity)) do
      build(state, handler, key, args, %{
        policy: policy,
        scope: scope,
        timeout_ms: timeout_ms,
        busy_message: busy_message,
        activity: activity
      })
    end
  end

  @doc "Cancels queued or running jobs matching `{source, key}` owned by the calling extension."
  @spec cancel(EditorAPI.state(), term()) ::
          :ok | {:error, :source_unavailable | :scheduler_unavailable}
  def cancel(%EditorState{} = state, key) do
    case InvocationContext.current_source() do
      {:ok, {:extension, _name} = source} ->
        EffectScheduler.cancel_resource(state.effect_scheduler, {__MODULE__, source, key})

      _unavailable ->
        {:error, :source_unavailable}
    end
  end

  @doc "Validates a job received from an extension callback before scheduling it."
  @spec cast(term()) :: {:ok, t()} | :error
  def cast(%__MODULE__{} = job), do: {:ok, job}
  def cast(_value), do: :error

  @doc "Validates that a proposal belongs to the current extension source."
  @spec owned_proposal(term()) ::
          {:ok, {CallbackInvoker.source(), t()}} | {:error, :not_owned | :invalid_job}
  def owned_proposal(%__MODULE__{source: source} = job) do
    case InvocationContext.current_source() do
      {:ok, ^source} -> {:ok, {source, job}}
      _not_owned -> {:error, :not_owned}
    end
  end

  def owned_proposal(_value), do: {:error, :invalid_job}

  @doc "Schedules an admitted async job, or displays a notice describing why it could not run."
  @spec submit(EditorState.t(), CallbackInvoker.source(), t()) :: EditorState.t()
  def submit(%EditorState{} = state, source, %__MODULE__{} = job) do
    case submit_result(state, source, job) do
      {:ok, next} -> next
      {:error, _reason, next} -> next
    end
  end

  @doc "Schedules an admitted async job and reports whether scheduling succeeded alongside the updated state."
  @spec submit_result(EditorState.t(), CallbackInvoker.source(), t()) ::
          {:ok, EditorState.t()} | {:error, term(), EditorState.t()}
  def submit_result(%EditorState{} = state, source, %__MODULE__{source: source} = job) do
    with {:ok, job} <- bind_panel(job),
         :ok <- admission_status(state, job),
         {:ok, _id, _phase} <- EffectScheduler.schedule(state.effect_scheduler, request(job)) do
      {:ok, state}
    else
      {:error, :queue_full} ->
        {:error, :queue_full, EditorAPI.notice(state, job.busy_message)}

      {:error, reason} ->
        {:error, reason, EditorAPI.notice(state, "Async job was not scheduled")}
    end
  end

  def submit_result(%EditorState{} = state, _source, %__MODULE__{}) do
    {:error, :source_mismatch,
     EditorAPI.notice(state, "Async job does not belong to this extension")}
  end

  @spec bind_panel(t()) :: {:ok, t()} | {:error, :stale_activation}
  defp bind_panel(%__MODULE__{source: source, activation: activation, admission: admission} = job) do
    case InvocationContext.current_panel() do
      nil ->
        {:ok, job}

      {_, {%{source: ^source, activation: ^activation, admission: ^admission} = origin, binding}} ->
        panel = {origin, Publication.job_binding(binding)}

        if job.panel in [nil, panel],
          do: {:ok, %{job | panel: panel}},
          else: {:error, :stale_activation}

      _ ->
        {:error, :stale_activation}
    end
  end

  @impl true
  @spec run(t()) :: Handler.result()
  def run(%__MODULE__{} = job) do
    run = fn -> invoke(job, :run, [job.args], :async_job) end
    result = if job.panel, do: InvocationContext.with_panel(job.panel, :worker, run), else: run.()

    case result do
      {:error, {:source_unavailable, _, _, _, :panel_changed}} ->
        {:error, :panel_changed}

      {:ok, {:ok, _value} = result} ->
        result

      {:ok, {:error, _reason} = result} ->
        result

      {:ok, other} ->
        {:error, CallbackInvoker.invalid_return(job.source, job.handler, :run, other)}

      {:error, _failure} = error ->
        error
    end
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{value: {:canceled, :source_canceled}} = outcome), do: {state, outcome}

  def apply(state, %Outcome{request: %{effect: job}, value: :running} = outcome) do
    if function_exported?(job.handler, :on_start, 2) and admission_status(state, job) == :ok do
      deliver(state, job, :on_start, [job.args], outcome)
    else
      {state, outcome}
    end
  end

  def apply(state, %Outcome{request: %{effect: job}, value: {status, _} = value} = outcome)
      when status in [:completed, :failed, :canceled] do
    case admission_status(state, job) do
      :ok ->
        deliver(state, job, :on_result, [value, job.args], outcome)

      {:error, reason} ->
        maybe_deliver_stale(state, job, reason, Outcome.stale(outcome, reason))
    end
  end

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {:canceled, :source_canceled}}), do: false

  def render?(%Outcome{value: {status, _}}),
    do: status in [:completed, :failed, :canceled, :stale]

  def render?(%Outcome{value: :running}), do: true
  def render?(%Outcome{}), do: false

  @spec build(
          EditorState.t(),
          module(),
          term(),
          term(),
          %{
            policy: Policy.t(),
            scope: scope(),
            timeout_ms: pos_integer(),
            busy_message: String.t(),
            activity: atom() | nil
          }
        ) :: result()
  defp build(state, handler, key, args, opts) do
    with {:ok, {:extension, _name} = source} <- InvocationContext.current_source(),
         admission when is_pid(admission) <- admission_server(source),
         {:ok, activation} <- CodeLease.activation(source, handler, server: admission),
         {:ok, job} <-
           bind_panel(%__MODULE__{
             source: source,
             activation: activation,
             key: key,
             handler: handler,
             args: args,
             policy: opts.policy,
             scope: opts.scope,
             timeout_ms: opts.timeout_ms,
             busy_message: opts.busy_message,
             origin: origin(state, opts.scope),
             admission: admission,
             activity: opts.activity
           }) do
      {:ok, job}
    else
      _unavailable -> {:error, :source_unavailable}
    end
  end

  @spec admission_server(CallbackInvoker.source()) :: pid() | nil
  defp admission_server(source) do
    case InvocationContext.current_publication() do
      %{source: ^source, admission: server} -> server
      _ -> Process.whereis(CodeLease)
    end
  end

  @spec panel_current?(InvocationContext.panel_scope() | nil) :: boolean()
  defp panel_current?(nil), do: true

  defp panel_current?({%{host: host}, {key, revision}}),
    do: Publication.current?(host, key, revision)

  @spec maybe_deliver_stale(EditorState.t(), t(), atom(), Outcome.t()) ::
          {EditorState.t(), Outcome.t()}
  defp maybe_deliver_stale(state, _job, reason, outcome)
       when reason in [:source_unavailable, :panel_changed], do: {state, outcome}

  defp maybe_deliver_stale(state, job, reason, outcome) do
    if function_exported?(job.handler, :on_stale, 3) and
         CodeLease.activation(job.source, job.handler, server: job.admission) ==
           {:ok, job.activation} do
      deliver(state, job, :on_stale, [reason, job.args], outcome)
    else
      {state, outcome}
    end
  end

  @spec admission_status(EditorState.t(), t()) :: :ok | {:error, atom()}
  defp admission_status(state, job) do
    cond do
      state.effect_scheduler == nil ->
        {:error, :scheduler_unavailable}

      CodeLease.activation(job.source, job.handler, server: job.admission) !=
          {:ok, job.activation} ->
        {:error, :source_unavailable}

      not panel_current?(job.panel) or not panel_host?(state, job.panel) ->
        {:error, :panel_changed}

      origin(state, job.scope) != job.origin ->
        {:error, :scope_changed}

      true ->
        :ok
    end
  end

  @spec panel_host?(EditorState.t(), InvocationContext.panel_scope() | nil) :: boolean()
  defp panel_host?(_state, nil), do: true

  defp panel_host?(state, {%{host: host}, _binding}),
    do: state.extension_surfaces.panel_publication == host

  @spec request(t()) :: Request.t()
  defp request(%__MODULE__{} = job) do
    Request.new(job, {__MODULE__, job.source, job.key}, job.policy,
      source: job.source,
      source_activation: {job.admission, job.activation},
      timeout_ms: job.timeout_ms,
      activity: job.activity
    )
  end

  @spec deliver(EditorState.t(), t(), atom(), [term()], Outcome.t()) ::
          {EditorState.t(), Outcome.t()}
  defp deliver(state, job, callback, args, outcome) do
    run = fn ->
      Sidebar.with_editor_selection(state, fn ->
        invoke(job, callback, [state | args], :async_job_result)
      end)
    end

    result = if job.panel, do: InvocationContext.with_panel(job.panel, :result, run), else: run.()

    case result do
      {:ok, %EditorState{} = updated} ->
        {updated, outcome}

      {:ok, other} ->
        _failure = CallbackInvoker.invalid_return(job.source, job.handler, callback, other)
        {state, outcome}

      {:error, {:source_unavailable, _, _, _, :panel_changed}} when outcome.value == :running ->
        {state, outcome}

      {:error, {:source_unavailable, _, _, _, :panel_changed}} ->
        {state, Outcome.stale(outcome, :panel_changed)}

      {:error, _failure} ->
        {state, outcome}
    end
  end

  @spec invoke(t(), atom(), [term()], atom()) :: CallbackInvoker.result(term())
  defp invoke(job, function, args, semantics) do
    CallbackInvoker.invoke_in_activation(
      job.source,
      job.activation,
      job.handler,
      function,
      args,
      semantics,
      job.admission
    )
  end

  @spec origin(EditorState.t(), scope()) :: term()
  defp origin(_state, :none), do: :none

  defp origin(%EditorState{workspace: %{file_tree: tree}, shell_runtime: shell}, :workspace) do
    {Shell.Runtime.identity(shell), tree.project_root, tree.original_root,
     FileTree.presentation_generation(tree)}
  end

  defp origin(%EditorState{shell_runtime: shell} = state, :active_buffer) do
    {Shell.Runtime.identity(shell), state.workspace.buffers.active}
  end

  defp origin(
         %EditorState{workspace: %{file_tree: tree}, shell_runtime: shell} = state,
         :active_path_or_workspace
       ) do
    active_target = if EditorAPI.project_root(state) == nil, do: EditorAPI.active_path(state)

    {Shell.Runtime.identity(shell), tree.project_root, tree.original_root,
     FileTree.presentation_generation(tree), active_target}
  end

  @spec validate_data(term()) :: :ok | {:error, :invalid_arguments}
  defp validate_data(value) do
    if data?(value), do: :ok, else: {:error, :invalid_arguments}
  end

  @spec normalize_policy(term()) :: {:ok, Policy.t()} | {:error, :invalid_options}
  defp normalize_policy(:single_flight), do: {:ok, Policy.fifo(0)}

  defp normalize_policy({:fifo, max_queued})
       when is_integer(max_queued) and max_queued in 0..64,
       do: {:ok, Policy.fifo(max_queued)}

  defp normalize_policy(:latest_wins), do: {:ok, Policy.latest_wins()}

  defp normalize_policy({:coalescing, max_queued})
       when is_integer(max_queued) and max_queued in 1..64,
       do: {:ok, Policy.coalescing(max_queued)}

  defp normalize_policy(_other), do: {:error, :invalid_options}

  @spec normalize_scope(term()) :: {:ok, scope()} | {:error, :invalid_options}
  defp normalize_scope(scope)
       when scope in [:none, :workspace, :active_buffer, :active_path_or_workspace],
       do: {:ok, scope}

  defp normalize_scope(_other), do: {:error, :invalid_options}

  @spec normalize_timeout(term()) :: {:ok, pos_integer()} | {:error, :invalid_options}
  defp normalize_timeout(timeout_ms)
       when is_integer(timeout_ms) and timeout_ms > 0 and timeout_ms <= @max_timeout_ms,
       do: {:ok, timeout_ms}

  defp normalize_timeout(_other), do: {:error, :invalid_options}

  @spec normalize_busy_message(term()) :: {:ok, String.t()} | {:error, :invalid_options}
  defp normalize_busy_message(message) when is_binary(message), do: {:ok, message}
  defp normalize_busy_message(_other), do: {:error, :invalid_options}

  @spec normalize_activity(term()) :: {:ok, atom() | nil} | {:error, :invalid_options}
  defp normalize_activity(nil), do: {:ok, nil}
  defp normalize_activity(activity) when is_atom(activity), do: {:ok, activity}
  defp normalize_activity(_other), do: {:error, :invalid_options}

  @doc "Checks that a job argument is immutable plain data."
  @spec data?(term()) :: boolean()
  def data?(value) when is_atom(value) or is_number(value) or is_bitstring(value), do: true
  def data?([]), do: true
  def data?([head | tail]), do: data?(head) and data?(tail)

  def data?(value) when is_map(value) and not is_struct(value),
    do: Enum.all?(value, fn {key, item} -> data?(key) and data?(item) end)

  def data?(value) when is_tuple(value), do: tuple_data?(value, tuple_size(value) - 1)
  def data?(_value), do: false

  @spec tuple_data?(tuple(), integer()) :: boolean()
  defp tuple_data?(_tuple, -1), do: true
  defp tuple_data?(tuple, index), do: data?(elem(tuple, index)) and tuple_data?(tuple, index - 1)
end
