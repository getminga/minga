defmodule MingaAgent.Session.Connection do
  @moduledoc """
  Owns the nonpersistent target epoch and one explicitly requested setup operation.

  This is not a readiness lifecycle. Resolver and provider facts are retained only
  to preserve their structured kinds for the derived public snapshot. Transitions
  are pure; Session owns monitoring, cancellation delivery and credential effects.
  """

  alias MingaAgent.Event
  alias MingaAgent.ModelGateway
  alias MingaAgent.ModelResolver
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ConnectionTarget

  @type method ::
          {:api_key, String.t()}
          | {:gateway_token, ModelGateway.t()}
          | :oauth_browser
          | :oauth_manual
  @type dependency :: {pid(), reference()}
  @type notification :: {pid(), term()} | nil
  @type admission :: {dependency(), notification()}
  @type operation ::
          :none
          | {:pending, reference(), ConnectionTarget.t(), method(),
             {dependency(), notification(), reference() | nil}, dependency() | nil}
          | {:cancelled, reference(), ConnectionTarget.t()}
          | {:committed, reference(), ConnectionTarget.t()}
          | {:failed, reference(), ConnectionTarget.t()}
  @type refusal ::
          :stale_target
          | :invalid_ref
          | :superseded
          | :cancelled
          | :already_committed
          | :method_mismatch
          | :unauthorized_writer
          | :not_pending
          | :operation_pending
          | :worker_already_registered
          | :credential_store_failed

  @type t :: %__MODULE__{
          epoch: reference(),
          conversation: reference(),
          operation: operation(),
          issued_refs: MapSet.t(reference()),
          resolver_problem: ModelResolver.resolution_error() | nil,
          provider_problem: Event.Error.kind() | :startup_failed | nil,
          published: ConnectionSnapshot.t() | nil
        }

  @enforce_keys [:epoch, :conversation]
  defstruct [
    :epoch,
    :conversation,
    :resolver_problem,
    :provider_problem,
    :published,
    operation: :none,
    issued_refs: MapSet.new()
  ]

  @doc "Creates an isolated live target generation."
  @spec new(ModelResolver.resolution_error() | nil) :: t()
  def new(problem \\ nil),
    do: %__MODULE__{epoch: make_ref(), conversation: make_ref(), resolver_problem: problem}

  @doc "Invalidates a committed conversation replacement, including old commit receipts."
  @spec invalidate(t()) :: t()
  def invalidate(%__MODULE__{} = connection),
    do: invalidate_epoch(%{connection | conversation: make_ref()})

  @spec invalidate_epoch(t()) :: t()
  defp invalidate_epoch(%__MODULE__{operation: {:pending, ref, target, _, _, _}} = connection),
    do: %{connection | epoch: make_ref(), operation: {:cancelled, ref, target}}

  defp invalidate_epoch(%__MODULE__{operation: {:committed, _, _}} = connection),
    do: %{connection | epoch: make_ref(), operation: :none}

  defp invalidate_epoch(%__MODULE__{} = connection), do: %{connection | epoch: make_ref()}

  @doc "Changes selection generation without losing a successful writer receipt."
  @spec selection_changed(t()) :: t()
  def selection_changed(%__MODULE__{operation: {:committed, _, _}} = connection),
    do: %{connection | epoch: make_ref()}

  def selection_changed(%__MODULE__{} = connection), do: invalidate_epoch(connection)

  @doc "Admits a new operation when no pending operation holds unretired dependencies."
  @spec begin(
          t(),
          ConnectionTarget.t(),
          method(),
          dependency(),
          notification(),
          reference() | nil
        ) ::
          {:ok, t(), reference()} | {:error, :operation_pending | :stale_target}
  def begin(connection, target, method, owner, notify \\ nil, gateway_registration \\ nil)

  def begin(
        %__MODULE__{operation: {:pending, _, _, _, _, _}},
        _target,
        _method,
        _owner,
        _notify,
        _registration
      ),
      do: {:error, :operation_pending}

  def begin(
        %__MODULE__{epoch: epoch} = connection,
        %ConnectionTarget{epoch: target_epoch} = target,
        method,
        owner,
        notify,
        gateway_registration
      ) do
    if target_epoch == epoch do
      ref = make_ref()

      next = %{
        connection
        | operation: {:pending, ref, target, method, {owner, notify, gateway_registration}, nil},
          issued_refs: MapSet.put(connection.issued_refs, ref)
      }

      {:ok, next, ref}
    else
      {:error, :stale_target}
    end
  end

  @doc "Checks target/epoch freshness first, then receipt validity, then exact operation state."
  @spec authorize(t(), ConnectionTarget.t(), reference(), ConnectionTarget.t()) ::
          :ok | {:error, refusal()}
  def authorize(%__MODULE__{} = connection, target, ref, current) do
    cond do
      target != current or target.epoch != connection.epoch or
          stale_operation_target?(connection.operation, current, connection.epoch) ->
        {:error, :stale_target}

      not (is_reference(ref) and MapSet.member?(connection.issued_refs, ref)) ->
        {:error, :invalid_ref}

      true ->
        authorize_issued_ref(connection.operation, target, ref)
    end
  end

  @spec stale_operation_target?(operation(), ConnectionTarget.t(), reference()) :: boolean()
  defp stale_operation_target?(:none, _current, _epoch), do: false

  defp stale_operation_target?({_tag, _ref, op_target}, current, epoch),
    do: op_target != current or op_target.epoch != epoch

  defp stale_operation_target?({:pending, _ref, op_target, _method, _adm, _w}, current, epoch),
    do: op_target != current or op_target.epoch != epoch

  @spec authorize_issued_ref(operation(), ConnectionTarget.t(), reference()) ::
          :ok | {:error, refusal()}
  defp authorize_issued_ref({:pending, ref, target, _method, _admission, _worker}, target, ref),
    do: :ok

  defp authorize_issued_ref({:committed, ref, target}, target, ref),
    do: {:error, :already_committed}

  defp authorize_issued_ref({:cancelled, ref, target}, target, ref),
    do: {:error, :cancelled}

  defp authorize_issued_ref({:failed, ref, target}, target, ref),
    do: {:error, :credential_store_failed}

  defp authorize_issued_ref(_operation, _target, _ref),
    do: {:error, :superseded}

  @doc "Checks the credential writer against the method that was admitted."
  @spec match_method(t(), method() | :oauth) :: :ok | {:error, :method_mismatch}
  def match_method(%__MODULE__{operation: {:pending, _, _, op_method, _, _}}, method) do
    if method_matches?(op_method, method), do: :ok, else: {:error, :method_mismatch}
  end

  def match_method(%__MODULE__{}, _method), do: {:error, :method_mismatch}

  @spec method_matches?(method(), method() | :oauth) :: boolean()
  defp method_matches?(op_method, :oauth) when op_method in [:oauth_browser, :oauth_manual],
    do: true

  defp method_matches?(op_method, method), do: op_method == method

  @doc "Binds acquisition once when pending, never replacing an already owned worker."
  @spec register_worker(t(), dependency()) ::
          {:ok, t()} | {:error, :not_pending | :worker_already_registered}
  def register_worker(
        %__MODULE__{operation: {:pending, ref, target, method, owner, nil}} = c,
        worker
      ),
      do: {:ok, %{c | operation: {:pending, ref, target, method, owner, worker}}}

  def register_worker(%__MODULE__{operation: {:pending, _, _, _, _, _pending}}, _worker),
    do: {:error, :worker_already_registered}

  def register_worker(%__MODULE__{}, _worker), do: {:error, :not_pending}
  @doc "Cancels admitted work; receipts distinguish cancellation from persistence."
  @spec cancel(t()) :: {:cancelled, t()} | {:error, refusal()}
  def cancel(%__MODULE__{operation: {:pending, ref, target, _, _, _}} = c),
    do: {:cancelled, %{c | operation: {:cancelled, ref, target}}}

  def cancel(%__MODULE__{operation: {:committed, _, _}}), do: {:error, :already_committed}
  def cancel(%__MODULE__{operation: {:cancelled, _, _}}), do: {:error, :cancelled}
  def cancel(%__MODULE__{operation: {:failed, _, _}}), do: {:error, :credential_store_failed}
  def cancel(%__MODULE__{operation: :none}), do: {:error, :superseded}

  @doc "Retains a secret-free receipt only after target/epoch freshness, exact registered writer, admitted method, and explicit store success."
  @spec committed(
          t(),
          ConnectionTarget.t(),
          reference(),
          pid() | dependency(),
          method() | :oauth,
          :ok | {:error, term()}
        ) :: {:committed, t()} | {:error, refusal()}
  def committed(
        %__MODULE__{} = c,
        %ConnectionTarget{} = current,
        ref,
        writer,
        method,
        store_result
      ) do
    cond do
      stale_operation_target?(c.operation, current, c.epoch) ->
        {:error, :stale_target}

      not (is_reference(ref) and MapSet.member?(c.issued_refs, ref)) ->
        {:error, :invalid_ref}

      true ->
        commit_issued_ref(c, ref, writer, method, store_result)
    end
  end

  @spec commit_issued_ref(
          t(),
          reference(),
          pid() | dependency(),
          method() | :oauth,
          :ok | {:error, term()}
        ) ::
          {:committed, t()} | {:error, refusal()}
  defp commit_issued_ref(
         %__MODULE__{operation: {:pending, ref, target, op_method, _admission, worker}} = c,
         ref,
         writer,
         method,
         store_result
       ) do
    cond do
      not matching_writer?(worker, writer) ->
        {:error, :unauthorized_writer}

      not method_matches?(op_method, method) ->
        {:error, :method_mismatch}

      store_result != :ok ->
        {:error, :credential_store_failed}

      true ->
        {:committed, %{c | operation: {:committed, ref, target}, provider_problem: nil}}
    end
  end

  defp commit_issued_ref(%__MODULE__{operation: {:committed, ref, _}}, ref, _w, _m, _s),
    do: {:error, :already_committed}

  defp commit_issued_ref(%__MODULE__{operation: {:cancelled, ref, _}}, ref, _w, _m, _s),
    do: {:error, :cancelled}

  defp commit_issued_ref(%__MODULE__{operation: {:failed, ref, _}}, ref, _w, _m, _s),
    do: {:error, :credential_store_failed}

  defp commit_issued_ref(%__MODULE__{}, _ref, _writer, _method, _store_result),
    do: {:error, :superseded}

  @spec matching_writer?(dependency() | nil, pid() | dependency()) :: boolean()
  defp matching_writer?({worker_pid, _mon} = worker, writer) when is_pid(worker_pid),
    do: writer == worker or writer == worker_pid

  defp matching_writer?(_worker, _writer), do: false

  @doc "Retires a failed writer without retaining its material or error text."
  @spec failed(t()) :: {:failed, t()} | {:error, refusal()}
  def failed(%__MODULE__{operation: {:pending, ref, target, _, _, _}} = c),
    do: {:failed, %{c | operation: {:failed, ref, target}}}

  def failed(%__MODULE__{operation: {:committed, _, _}}), do: {:error, :already_committed}
  def failed(%__MODULE__{operation: {:cancelled, _, _}}), do: {:error, :cancelled}
  def failed(%__MODULE__{operation: {:failed, _, _}}), do: {:error, :credential_store_failed}
  def failed(%__MODULE__{operation: :none}), do: {:error, :superseded}

  @doc "Matches dependency death by both monitor and PID."
  @spec dependency_down(t(), dependency()) :: {:cancelled, t()} | :unrelated
  def dependency_down(
        %__MODULE__{operation: {:pending, _, _, _, {owner, _, _}, worker}} = c,
        dependency
      )
      when dependency == owner or dependency == worker, do: cancel(c)

  def dependency_down(%__MODULE__{}, _dependency), do: :unrelated

  @doc "Returns the captured operation identity and exact dependencies for cleanup."
  @spec pending(t()) ::
          {reference(), ConnectionTarget.t(), method(), admission(), dependency() | nil} | nil
  def pending(%__MODULE__{
        operation: {:pending, ref, target, method, {owner, notice, _}, worker}
      }),
      do: {ref, target, method, {owner, notice}, worker}

  def pending(%__MODULE__{}), do: nil

  @doc "Returns the registration admitted for the pending gateway setup."
  @spec gateway_registration(t()) :: reference() | nil
  def gateway_registration(%__MODULE__{operation: {:pending, _, _, _, {_, _, registration}, _}}),
    do: registration

  def gateway_registration(%__MODULE__{}), do: nil

  @doc "Projects exact setup identity without worker, owner or acquisition material."
  @spec activity(t()) :: ConnectionSnapshot.operation()
  def activity(%__MODULE__{operation: {:pending, ref, _, _, _, _}}), do: {:connecting, ref}
  def activity(%__MODULE__{}), do: :idle

  @doc "Retains typed resolver facts, never reverse-engineering display strings."
  @spec resolved(t(), ModelResolver.resolution_error() | nil) :: t()
  def resolved(%__MODULE__{} = c, problem), do: %{c | resolver_problem: problem}

  @doc "Retains only connection-relevant provider kinds, not ordinary tool/turn errors."
  @spec provider_failed(t(), Event.Error.kind() | :startup_failed) :: t()
  def provider_failed(%__MODULE__{} = c, kind)
      when kind in [
             :auth_failed,
             :rate_limited,
             :usage_limit_reached,
             :overloaded,
             :timeout,
             :unreachable,
             :invalid_model,
             :provider_error,
             :startup_failed
           ],
      do: %{c | provider_problem: kind}

  def provider_failed(%__MODULE__{} = c, _kind), do: c

  @doc "Clears the old provider problem after successful attachment or explicit retry."
  @spec provider_recovered(t()) :: t()
  def provider_recovered(%__MODULE__{} = c), do: %{c | provider_problem: nil}

  @doc "Projects the retained structured connection problem."
  @spec problem(t()) :: ConnectionSnapshot.problem() | nil
  def problem(%__MODULE__{resolver_problem: reason}) when reason != nil,
    do: {:resolution, reason}

  def problem(%__MODULE__{provider_problem: kind}) when kind != nil, do: {:provider, kind}
  def problem(%__MODULE__{}), do: nil

  @doc "Remembers the last emitted derived value to avoid duplicate change events."
  @spec published(t(), ConnectionSnapshot.t()) :: t()
  def published(%__MODULE__{} = c, snapshot), do: %{c | published: snapshot}
end
