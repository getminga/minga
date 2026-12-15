defmodule MingaEditor.Frontend.Manager.ConnectedTransport do
  @moduledoc """
  Keeps packet framing alive for the lifetime of the connected BEAM's pipes.

  Closing and reopening an fd Port loses bytes already read into its partial
  packet. Only this process owns the Port; the attached Manager owns handshake,
  writes directly to the Port, and receives complete input packets in order.
  """

  # If this owner itself dies, there is no packet boundary to restart from.
  use GenServer, restart: :temporary

  @type opener :: (term(), [term()] -> port())
  @type closed_reason :: :eof | {:exit, term()} | {:exit_status, non_neg_integer()}
  @type attach_result ::
          {:fresh | :reused, port()} | {:closed, closed_reason()} | :already_attached
  @typep recipient :: {pid(), reference()}
  @typep attachment ::
           {:unopened, opener()} | {:open, port(), recipient() | nil} | {:closed, closed_reason()}
  @typep state :: {attachment(), pid() | nil}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Attaches the calling Manager, identifying whether this pipe has already had an owner."
  @spec attach(GenServer.server()) :: attach_result()
  def attach(server), do: GenServer.call(server, :attach)

  @doc "Keeps the Editor's input subscription across Manager generations."
  @spec subscribe_editor() :: :ok
  def subscribe_editor, do: GenServer.call(__MODULE__, :subscribe_editor)

  @doc "Checks the exact Manager authorized to open a new frontend connection epoch."
  @spec current_manager?(pid()) :: boolean()
  def current_manager?(manager), do: GenServer.call(__MODULE__, {:current_manager?, manager})

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, {{:unopened, Keyword.get(opts, :port_opener, &Port.open/2)}, nil}}
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) ::
          {:reply, attach_result() | :ok | boolean(), state()}
  def handle_call(:attach, {manager, _tag}, {{:unopened, open}, editor}) do
    port = open.({:fd, 0, 1}, [:binary, {:packet, 4}, :eof])
    attach(:fresh, port, manager, editor)
  end

  def handle_call(:attach, {manager, _tag}, {{:open, port, nil}, editor}),
    do: attach(:reused, port, manager, editor)

  def handle_call(:attach, from, {{:open, port, {previous, ref}}, editor} = state) do
    if Process.alive?(previous) do
      {:reply, :already_attached, state}
    else
      Process.demonitor(ref, [:flush])
      handle_call(:attach, from, {{:open, port, nil}, editor})
    end
  end

  def handle_call(:attach, _from, {{:closed, reason}, _editor} = state),
    do: {:reply, {:closed, reason}, state}

  def handle_call(:subscribe_editor, {editor, _tag}, {attachment, _previous_editor}) do
    case attachment do
      {:open, _port, {manager, _ref}} -> send(manager, {:connected_editor, editor})
      _ -> :ok
    end

    {:reply, :ok, {attachment, editor}}
  end

  def handle_call({:current_manager?, manager}, _from, {{:open, _, {manager, _}}, _} = state),
    do: {:reply, Process.alive?(manager), state}

  def handle_call({:current_manager?, _manager}, _from, state), do: {:reply, false, state}

  @spec attach(:fresh | :reused, port(), pid(), pid() | nil) :: {:reply, attach_result(), state()}
  defp attach(kind, port, manager, editor) do
    if editor, do: send(manager, {:connected_editor, editor})
    {:reply, {kind, port}, {{:open, port, {manager, Process.monitor(manager)}}, editor}}
  end

  @impl true
  @spec handle_info(term(), state()) :: {:noreply, state()}
  def handle_info({port, {:data, _}} = packet, {{:open, port, recipient}, _editor} = state) do
    forward(recipient, packet)
    {:noreply, state}
  end

  def handle_info({port, :eof}, {{:open, port, recipient}, editor}),
    do: close(recipient, editor, :eof)

  def handle_info({port, {:exit_status, status}}, {{:open, port, recipient}, editor}),
    do: close(recipient, editor, {:exit_status, status})

  def handle_info({:EXIT, port, :normal}, {{:open, port, recipient}, editor}),
    do: close(recipient, editor, :eof)

  def handle_info({:EXIT, port, reason}, {{:open, port, recipient}, editor}),
    do: close(recipient, editor, {:exit, reason})

  def handle_info({:DOWN, ref, :process, manager, _}, {{:open, port, {manager, ref}}, editor}),
    do: {:noreply, {{:open, port, nil}, editor}}

  def handle_info(_message, state), do: {:noreply, state}

  @spec close(recipient() | nil, pid() | nil, closed_reason()) :: {:noreply, state()}
  defp close(recipient, editor, reason) do
    forward(recipient, {:connected_transport_closed, reason})
    if recipient, do: Process.demonitor(elem(recipient, 1), [:flush])
    {:noreply, {{:closed, reason}, editor}}
  end

  @spec forward(recipient() | nil, term()) :: :ok
  defp forward(nil, _message), do: :ok

  defp forward({manager, _ref}, message) do
    send(manager, message)
    :ok
  end
end
