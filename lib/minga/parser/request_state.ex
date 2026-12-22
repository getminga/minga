defmodule Minga.Parser.RequestState do
  @moduledoc """
  Owned state for sequence-fenced parser requests.

  Request handlers perform replies and Port writes; this module alone constructs
  and updates the request aggregate installed by `Minga.Parser.Worker`.
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.RenderRevision

  @type command_builder :: (pos_integer(), non_neg_integer() -> binary())
  @type client :: GenServer.from() | {:exact, GenServer.from(), ChangeLog.sequence()}
  @type fence :: {ChangeLog.sequence(), RenderRevision.t()}
  @type deferred_request(fence) :: %{
          from: client(),
          buffer: pid(),
          command_builder: command_builder(),
          fence: fence
        }
  @type deferred_request :: deferred_request(fence() | nil)
  @type in_flight_request :: %{
          from: client(),
          buffer: pid(),
          token: reference(),
          revision_handle: RenderRevision.t(),
          opcode: byte()
        }

  defstruct next_id: 1, deferred: %{}, in_flight: %{}

  @type t :: %__MODULE__{
          next_id: pos_integer(),
          deferred: %{reference() => deferred_request()},
          in_flight: %{non_neg_integer() => in_flight_request()}
        }

  @doc "Constructs empty parser request state."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Defers a request until its first matching buffer snapshot."
  @spec defer(t(), reference(), deferred_request(nil)) :: t()
  def defer(%__MODULE__{} = state, token, %{fence: nil} = request)
      when is_reference(token) do
    %{state | deferred: Map.put(state.deferred, token, request)}
  end

  @doc "Consumes a matching fence and records the snapshot sequence and its live read handle."
  @spec satisfy_fence(t(), reference(), pid(), fence()) ::
          {:ok, t()} | {:superseded, client(), t()} | :stale
  def satisfy_fence(%__MODULE__{} = state, token, buffer, {sequence, _handle} = fence)
      when is_reference(token) and is_pid(buffer) and is_integer(sequence) and sequence >= 0 do
    case Map.get(state.deferred, token) do
      %{buffer: ^buffer, fence: nil, from: {:exact, _, expected} = from}
      when expected != sequence ->
        {:superseded, from, %{state | deferred: Map.delete(state.deferred, token)}}

      %{buffer: ^buffer, fence: nil} = request ->
        request = %{request | fence: fence}
        {:ok, %{state | deferred: Map.put(state.deferred, token, request)}}

      _ ->
        :stale
    end
  end

  @doc "Removes ready deferred requests for one synchronized buffer."
  @spec take_ready(t(), pid(), (deferred_request() -> boolean())) ::
          {[{reference(), deferred_request()}], t()}
  def take_ready(%__MODULE__{} = state, buffer, ready?) when is_function(ready?, 1) do
    ready =
      Enum.filter(state.deferred, fn {_token, request} ->
        request.buffer == buffer and ready?.(request)
      end)

    case ready do
      [] ->
        {[], state}

      ready ->
        deferred =
          Enum.reduce(ready, state.deferred, fn {token, _request}, waiting ->
            Map.delete(waiting, token)
          end)

        {ready, %{state | deferred: deferred}}
    end
  end

  @doc "Allocates an ID, encodes its command, and records its opcode for reply correlation."
  @spec emit(t(), deferred_request(fence()), reference(), pos_integer()) ::
          {pos_integer(), binary(), t()}
  def emit(%__MODULE__{} = state, %{fence: {_sequence, handle}} = request, token, buffer_id) do
    id = state.next_id
    <<opcode, _::binary>> = command = request.command_builder.(buffer_id, id)

    sent = %{
      from: request.from,
      buffer: request.buffer,
      token: token,
      revision_handle: handle,
      opcode: opcode
    }

    {id, command, %{state | next_id: id + 1, in_flight: Map.put(state.in_flight, id, sent)}}
  end

  @doc "Checks the opcode of a still-pending request without consuming it."
  @spec matches_opcode?(t(), non_neg_integer(), byte()) :: boolean()
  def matches_opcode?(%__MODULE__{} = state, id, opcode) do
    match?(%{opcode: ^opcode}, Map.get(state.in_flight, id))
  end

  @doc "Removes a deferred request by token."
  @spec pop_deferred(t(), reference()) :: {deferred_request() | nil, t()}
  def pop_deferred(%__MODULE__{} = state, token) do
    {request, deferred} = Map.pop(state.deferred, token)
    {request, %{state | deferred: deferred}}
  end

  @doc "Removes an in-flight request by parser request ID."
  @spec pop_in_flight(t(), non_neg_integer()) :: {in_flight_request() | nil, t()}
  def pop_in_flight(%__MODULE__{} = state, id) do
    {request, in_flight} = Map.pop(state.in_flight, id)
    {request, %{state | in_flight: in_flight}}
  end

  @doc "Removes the in-flight request associated with a fence token."
  @spec pop_in_flight_by_token(t(), reference()) :: {in_flight_request() | nil, t()}
  def pop_in_flight_by_token(%__MODULE__{} = state, token) do
    case Enum.find(state.in_flight, fn {_id, request} -> request.token == token end) do
      nil -> {nil, state}
      {id, _request} -> pop_in_flight(state, id)
    end
  end

  @doc "Removes every deferred and in-flight request for one buffer."
  @spec take_buffer(t(), pid()) :: {[client()], t()}
  def take_buffer(%__MODULE__{} = state, buffer) do
    {failed_deferred, kept_deferred} =
      Enum.split_with(state.deferred, fn {_token, request} -> request.buffer == buffer end)

    {failed_in_flight, kept_in_flight} =
      Enum.split_with(state.in_flight, fn {_id, request} -> request.buffer == buffer end)

    replies =
      Enum.map(failed_deferred, fn {_token, request} -> request.from end) ++
        Enum.map(failed_in_flight, fn {_id, request} -> request.from end)

    {replies,
     %{
       state
       | deferred: Map.new(kept_deferred),
         in_flight: Map.new(kept_in_flight)
     }}
  end

  @doc "Removes every deferred and in-flight request."
  @spec take_all(t()) :: {[client()], t()}
  def take_all(%__MODULE__{} = state) do
    replies =
      Enum.map(state.deferred, fn {_token, request} -> request.from end) ++
        Enum.map(state.in_flight, fn {_id, request} -> request.from end)

    {replies, %{state | deferred: %{}, in_flight: %{}}}
  end
end
