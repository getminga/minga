defmodule Minga.Parser.RequestHandler do
  @moduledoc """
  Focused handlers for sequence-fenced parser requests.

  The manager installs returned request and buffer aggregates. This module owns
  the ordering of buffer snapshots, Port writes, request timers, and replies.
  """

  alias Minga.Buffer
  alias Minga.Buffer.RenderRevision
  alias Minga.Buffer.SyncSnapshot
  alias Minga.Parser.Budgets
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.EventCorrelation
  alias Minga.Parser.InFlight
  alias Minga.Parser.PortLifecycle
  alias Minga.Parser.RequestState

  @type command_builder :: RequestState.command_builder()
  @type result :: {:ok, term()} | {:error, :stale | :unavailable | :timeout}
  @type enqueue_result :: {:noreply, RequestState.t()} | {:reply, term(), RequestState.t()}
  @type snapshot_result ::
          {:handled, RequestState.t(), BufferRegistry.t(), pid()} | :unhandled

  @doc """
  Begins an atomic sequence fence for a synchronous parser-backed request.

  A buffer with syntax off has no tree in the parser, so its requests are answered `nil` at once instead of waiting out their timeout or reaching the parser. Every other request is tried, including one for a buffer whose last request ran past its budget or killed the parser.
  """
  @spec enqueue(
          port() | nil,
          BufferRegistry.t(),
          RequestState.t(),
          pid(),
          RequestState.client(),
          pos_integer(),
          command_builder()
        ) :: enqueue_result()
  def enqueue(nil, _buffers, requests, _buffer_pid, from, _timeout_ms, _builder),
    do: unavailable(from, requests)

  def enqueue(_port, buffers, requests, buffer_pid, from, timeout_ms, command_builder) do
    case BufferRegistry.fetch(buffers, buffer_pid) do
      {:ok, registration} ->
        if BufferRegistration.accepts_requests?(registration),
          do: defer(requests, registration, buffer_pid, from, timeout_ms, command_builder),
          else: unavailable(from, requests)

      :error ->
        unavailable(from, requests)
    end
  end

  @spec unavailable(RequestState.client(), RequestState.t()) :: enqueue_result()
  defp unavailable(from, requests),
    do: {:reply, reply_value(from, {:error, :unavailable}), requests}

  @doc "Consumes a request-fence snapshot and records its required sequence."
  @spec handle_snapshot(RequestState.t(), BufferRegistry.t(), SyncSnapshot.t()) ::
          snapshot_result()
  def handle_snapshot(requests, buffers, %SyncSnapshot{
        token: token,
        buffer: buffer_pid,
        sequence: sequence,
        revision_handle: handle
      }) do
    case RequestState.satisfy_fence(requests, token, buffer_pid, {sequence, handle}) do
      {:ok, requests} ->
        buffers =
          case BufferRegistry.fetch(buffers, buffer_pid) do
            {:ok, registration} ->
              BufferRegistry.put(
                buffers,
                buffer_pid,
                BufferRegistration.mark_dirty(registration, sequence)
              )

            :error ->
              buffers
          end

        {:handled, requests, buffers, buffer_pid}

      {:superseded, from, requests} ->
        reply(from, {:error, :stale})
        {:handled, requests, buffers, buffer_pid}

      :stale ->
        :unhandled
    end
  end

  @doc """
  Writes deferred requests for the exact completed sequence, recording each as parser work.

  A request for a superseded sequence is answered `nil`. Each written request has the time budget `budget_ms` (`Minga.Parser.Budgets`).
  """
  @spec flush_buffer(
          port() | nil,
          RequestState.t(),
          InFlight.t(),
          BufferRegistry.t(),
          pid(),
          Budgets.milliseconds()
        ) :: {RequestState.t(), InFlight.t()}
  def flush_buffer(port, requests, in_flight, buffers, buffer_pid, budget_ms) do
    case BufferRegistry.fetch(buffers, buffer_pid) do
      {:ok, registration} ->
        flush_ready(port, requests, in_flight, buffer_pid, registration, budget_ms)

      :error ->
        {fail_buffer(requests, buffer_pid), in_flight}
    end
  end

  @doc "Replies nil to a timed-out deferred or in-flight request."
  @spec timeout(RequestState.t(), reference()) :: RequestState.t()
  def timeout(requests, token) do
    case RequestState.pop_deferred(requests, token) do
      {nil, requests} ->
        timeout_in_flight(requests, token)

      {request, requests} ->
        reply(request.from, {:error, :timeout})
        requests
    end
  end

  @doc "Fails an in-flight request without accepting a tree result."
  @spec fail_request(RequestState.t(), non_neg_integer()) :: RequestState.t()
  def fail_request(requests, request_id) do
    case RequestState.pop_in_flight(requests, request_id) do
      {nil, requests} ->
        requests

      {request, requests} ->
        reply(request.from, {:error, :unavailable})
        requests
    end
  end

  @doc "Accepts a result only for its original tree, at the buffer's live sequence."
  @spec complete_result(
          RequestState.t(),
          BufferRegistry.t(),
          non_neg_integer(),
          pos_integer(),
          EventCorrelation.t(),
          term()
        ) :: RequestState.t()
  def complete_result(requests, buffers, request_id, buffer_id, tree, result) do
    case RequestState.pop_in_flight(requests, request_id) do
      {nil, requests} ->
        requests

      {request, requests} ->
        reply(request.from, live_result(buffers, request, buffer_id, tree, result))
        requests
    end
  end

  @spec live_result(
          BufferRegistry.t(),
          RequestState.in_flight_request(),
          pos_integer(),
          EventCorrelation.t(),
          term()
        ) :: term()
  defp live_result(buffers, %{buffer: buffer, revision_handle: handle}, buffer_id, tree, result) do
    case BufferRegistry.fetch(buffers, buffer) do
      {:ok, %BufferRegistration{id: ^buffer_id} = registration} ->
        # This read linearizes acceptance. The buffer publishes its revision
        # before replying to edits, even when its change notice is queued.
        if BufferRegistration.current_tree?(registration, tree) and
             RenderRevision.read(handle, buffer) == {:ok, tree.sequence},
           do: {:ok, result},
           else: {:error, :stale}

      _gone_or_replaced ->
        {:error, :stale}
    end
  end

  @doc "Fails deferred and in-flight requests associated with one buffer."
  @spec fail_buffer(RequestState.t(), pid()) :: RequestState.t()
  def fail_buffer(requests, buffer_pid) do
    {replies, requests} = RequestState.take_buffer(requests, buffer_pid)
    Enum.each(replies, &reply(&1, {:error, :unavailable}))
    requests
  end

  @doc "Fails every sequence-fenced and parser-in-flight buffer request."
  @spec fail_all(RequestState.t()) :: RequestState.t()
  def fail_all(requests) do
    {replies, requests} = RequestState.take_all(requests)
    Enum.each(replies, &reply(&1, {:error, :unavailable}))
    requests
  end

  @spec defer(
          RequestState.t(),
          BufferRegistration.t(),
          pid(),
          RequestState.client(),
          pos_integer(),
          command_builder()
        ) :: {:noreply, RequestState.t()}
  defp defer(requests, registration, buffer_pid, from, timeout_ms, command_builder) do
    token = make_ref()
    :ok = Buffer.request_sync_snapshot(buffer_pid, registration.synced_sequence, self(), token)
    Process.send_after(self(), {:buffer_request_timeout, token}, timeout_ms)

    request = %{
      from: from,
      buffer: buffer_pid,
      command_builder: command_builder,
      fence: nil
    }

    {:noreply, RequestState.defer(requests, token, request)}
  end

  @spec flush_ready(
          port() | nil,
          RequestState.t(),
          InFlight.t(),
          pid(),
          BufferRegistration.t(),
          Budgets.milliseconds()
        ) :: {RequestState.t(), InFlight.t()}
  defp flush_ready(port, requests, in_flight, buffer_pid, registration, budget_ms) do
    ready? = fn
      %{fence: {sequence, _handle}} -> BufferRegistration.settled_through?(registration, sequence)
      %{fence: nil} -> false
    end

    {ready, requests} = RequestState.take_ready(requests, buffer_pid, ready?)

    Enum.reduce(
      ready,
      {requests, in_flight},
      &emit_or_reject_request(port, registration, budget_ms, &1, &2)
    )
  end

  @spec emit_or_reject_request(
          port() | nil,
          BufferRegistration.t(),
          Budgets.milliseconds(),
          {reference(), RequestState.deferred_request()},
          {RequestState.t(), InFlight.t()}
        ) :: {RequestState.t(), InFlight.t()}
  defp emit_or_reject_request(
         port,
         registration,
         budget_ms,
         {token, %{fence: {sequence, _handle}} = request},
         {requests, in_flight}
       ) do
    if BufferRegistration.synchronized?(registration, sequence) do
      emit_request(port, registration, budget_ms, {token, request}, {requests, in_flight})
    else
      GenServer.reply(request.from, nil)
      {requests, in_flight}
    end
  end

  defp emit_or_reject_request(_port, _registration, _budget_ms, {_token, request}, pending) do
    GenServer.reply(request.from, nil)
    pending
  end

  @spec emit_request(
          port() | nil,
          BufferRegistration.t(),
          Budgets.milliseconds(),
          {reference(), RequestState.deferred_request()},
          {RequestState.t(), InFlight.t()}
        ) :: {RequestState.t(), InFlight.t()}
  defp emit_request(
         port,
         %BufferRegistration{synced_sequence: sequence} = registration,
         budget_ms,
         {token, %{fence: {sequence, handle}} = request},
         {requests, in_flight}
       ) do
    pending = %{from: request.from, buffer: request.buffer, token: token, revision_handle: handle}
    {request_id, sent_requests} = RequestState.emit(requests, pending)
    commands = Budgets.limit(budget_ms, request.command_builder.(registration.id, request_id))
    tree = BufferRegistration.completed_correlation(registration)
    owner = {:request, request_id, {request.buffer, registration.id}, sequence, tree}

    case PortLifecycle.write_unit(port, in_flight, owner, commands, budget_ms) do
      {:ok, in_flight} ->
        {sent_requests, in_flight}

      :closed ->
        reply(request.from, {:error, :unavailable})
        {requests, in_flight}
    end
  end

  defp emit_request(_port, _registration, _budget_ms, {_token, request}, pending) do
    reply(request.from, {:error, :stale})
    pending
  end

  @spec timeout_in_flight(RequestState.t(), reference()) :: RequestState.t()
  defp timeout_in_flight(requests, token) do
    case RequestState.pop_in_flight_by_token(requests, token) do
      {nil, requests} ->
        requests

      {request, requests} ->
        reply(request.from, {:error, :timeout})
        requests
    end
  end

  @spec reply(RequestState.client(), result()) :: :ok
  defp reply({:exact, from, _sequence}, result), do: GenServer.reply(from, result)
  defp reply(from, result), do: GenServer.reply(from, reply_value(from, result))

  @spec reply_value(RequestState.client(), result()) :: term()
  defp reply_value({:exact, _, _}, result), do: result
  defp reply_value(_from, {:ok, result}), do: result
  defp reply_value(_from, {:error, _reason}), do: nil
end
