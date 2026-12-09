defmodule Minga.Test.FakeCommand do
  @moduledoc """
  A `Minga.ExternalCommand` backend that starts nothing and reports only what the test tells it to.

  Hand it to the code under test as `command_backend: FakeCommand.backend(id)`. Starting a command sends the test
  `{:fake_command, id, :started, info}`, where `info` has the running process as `:pid`, the `:executable`, the
  `:args` and the start `:opts`. Each `next/2` then waits, however long its caller offered, for the test to send one
  event with `emit/3` (to the pid in `info`) or `script/2` (to the test process itself, before the code under test
  runs there): `{:data, binary}`, `{:exit_status, code}`, `:timeout` or `{:error, reason}`. A `:timeout` says the
  caller's wait passed, so a timeout happens exactly when the test sends it and never because time went by.

  Each `next/2` first sends `{:fake_command, id, :waiting}`: everything the code under test did with the previous event
  (callbacks, messages to other processes) has happened by then. Stopping the command sends
  `{:fake_command, id, :stopped}`, and writing input sends `{:fake_command, id, :input, data, close?}`, so a test can
  assert that the code under test stopped or fed it.

  `backend(id, hold_start: true)` keeps `start/3` from returning until the test emits `:start`, for a test that must act
  while the command is starting.
  """

  @behaviour Minga.ExternalCommand

  @enforce_keys [:id, :observer]
  defstruct [:id, :observer]

  @type event ::
          {:data, binary()}
          | {:exit_status, non_neg_integer()}
          | :timeout
          | {:error, term()}
          | :start
  @type t :: %__MODULE__{id: term(), observer: pid()}

  @doc "The `command_backend` option for a fake that reports to the calling test under `id`."
  @spec backend(term(), keyword()) :: {module(), keyword()}
  def backend(id, opts \\ []),
    do:
      {__MODULE__,
       fake_id: id, observer: self(), hold_start: Keyword.get(opts, :hold_start, false)}

  @doc "Queues events for a command that runs in the calling process."
  @spec script(term(), [event()]) :: :ok
  def script(id, events), do: Enum.each(events, &emit(self(), id, &1))

  @doc "Sends one event to the process running the fake command `id`."
  @spec emit(pid(), term(), event()) :: :ok
  def emit(pid, id, event) do
    send(pid, {:fake_command_event, id, event})
    :ok
  end

  @impl true
  @spec start(String.t(), [String.t()], keyword()) :: {:ok, t()}
  def start(executable, args, opts) do
    id = Keyword.fetch!(opts, :fake_id)
    observer = Keyword.fetch!(opts, :observer)
    start_opts = Keyword.drop(opts, [:fake_id, :observer, :hold_start])

    send(
      observer,
      {:fake_command, id, :started,
       %{pid: self(), executable: executable, args: args, opts: start_opts}}
    )

    if Keyword.get(opts, :hold_start, false) do
      receive do
        {:fake_command_event, ^id, :start} -> :ok
      end
    end

    {:ok, %__MODULE__{id: id, observer: observer}}
  end

  @impl true
  @spec next(t(), non_neg_integer() | :infinity) :: Minga.ExternalCommand.event()
  def next(%__MODULE__{id: id, observer: observer} = handle, _wait_ms) do
    send(observer, {:fake_command, id, :waiting})

    receive do
      {:fake_command_event, ^id, {:data, data}} -> {:data, data, handle}
      {:fake_command_event, ^id, {:exit_status, code}} -> {:exit_status, code, handle}
      {:fake_command_event, ^id, :timeout} -> {:timeout, handle}
      {:fake_command_event, ^id, {:error, reason}} -> {:error, reason, handle}
    end
  end

  @impl true
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{id: id, observer: observer}) do
    send(observer, {:fake_command, id, :stopped})
    drain(id)
  end

  @impl true
  @spec input_writer(t()) :: Minga.ExternalCommand.input_writer()
  def input_writer(%__MODULE__{id: id, observer: observer}) do
    fn data, close? ->
      send(observer, {:fake_command, id, :input, data, close?})
      :ok
    end
  end

  # Events the test queued that the code under test never read must not reach a later command with the same id.
  @spec drain(term()) :: :ok
  defp drain(id) do
    receive do
      {:fake_command_event, ^id, _event} -> drain(id)
    after
      0 -> :ok
    end
  end
end
