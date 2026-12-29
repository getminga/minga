defmodule Minga.Test.Storyboard.RemoteScene do
  @moduledoc "Controlled discovery receipts for Storyboard. The editor owns opening, selection, projection and dismissal."

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Distribution.ConnectionManager
  alias Minga.Test.Call
  alias Minga.Test.EditorCase
  alias MingaEditor.Commands.RemoteFiles
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.State.Remote
  alias MingaEditor.UI.Picker.RemoteFileSource

  @type hosts_hold :: {:hosts, :pending | :refreshing, pid()}
  @type t ::
          nil | {:file_result, reference(), term()} | {:saving, pid(), reference()} | hosts_hold()

  @doc "Holds the one inventory read that makes the starting Hosts frame pending or refreshing."
  @spec hold_hosts(atom()) :: {hosts_hold() | nil, [term()]}
  def hold_hosts(phase) when phase in [:pending, :refreshing] do
    id = make_ref()
    gate = start_supervised!({Task, &release_hosts_reader/0}, id: id)
    {{:hosts, phase, gate}, [id]}
  end

  def hold_hosts(_phase), do: {nil, []}

  @spec release_hosts_reader() :: :ok
  defp release_hosts_reader do
    receive do
      {:hosts_reader, reader, ref} ->
        receive do
          :refresh_hosts -> send(reader, {ref, :released})
        end
    end

    :ok
  end

  @doc "Runs inside the real manager load task; closing the fixture also unblocks it."
  @spec await_hosts_release(hosts_hold()) :: :ok | {:error, :unavailable}
  def await_hosts_release({:hosts, _, gate}) do
    ref = Process.monitor(gate)
    send(gate, {:hosts_reader, self(), ref})

    receive do
      {^ref, :released} ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, ^gate, _reason} ->
        {:error, :unavailable}
    end
  end

  @doc "Releases the existing read, even if the manager's load task has not started yet."
  @spec release_hosts(hosts_hold()) :: :ok
  def release_hosts({:hosts, _, gate}) do
    send(gate, :refresh_hosts)
    :ok
  end

  @spec seed(EditorCase.editor_ctx(), Path.t(), term()) :: {t(), [term()]}
  def seed(_, _, nil), do: {nil, []}

  def seed(ctx, root, :saving) do
    path = Path.join(root, "remote.txt")
    File.write!(path, "before\n")

    buffer =
      start_supervised!({BufferProcess, file_path: path, storage: {:remote, node(), path}},
        id: make_ref()
      )

    :ok = BufferProcess.insert_text(buffer, "edited ")
    id = make_ref()
    :ok = :telemetry.attach(id, [:minga, :remote, :file, :start], &__MODULE__.hold/4, buffer)
    Call.replace_state(ctx.editor, &BufferRegistry.retain_open_file(&1, buffer))
    {{:saving, buffer, id}, []}
  end

  def seed(ctx, _, {surface, phase}) do
    id = make_ref()
    entry = %{name: "studio", node: :studio@remote, cookie: :storyboard_private_cookie_0123456789}

    manager =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         servers: [entry],
         connect_fun: fn _ -> true end,
         set_cookie_fun: fn _, _ -> true end,
         events_registry: ctx.events_registry},
        id: id
      )

    ConnectionManager.lookup(:scene, manager)
    assert_receive {:remote_hosts, :scene, {:ok, [offer]}}

    result =
      case surface do
        :sessions ->
          entries =
            if phase == :stale do
              [
                %{
                  session_id: "audit",
                  pid: self(),
                  details:
                    {:available, %{title: "Review search indexing", status: :tool_executing}}
                }
              ]
            else
              []
            end

          snapshot = %{id: make_ref(), row: offer, entries: entries, phase: phase}

          Call.replace_state(ctx.editor, fn state ->
            %{
              state
              | remote: %{state.remote | manager: manager, session_lists: %{"studio" => snapshot}}
            }
          end)

          nil

        :files ->
          ConnectionManager.connect(offer, :scene, manager)
          assert_receive {:remote_hosts, :scene, {:connected, row}}

          items =
            if phase == :stale do
              RemoteFileSource.items(row, "/app", [
                "/app/lib/ledger/search.ex",
                "/app/test/search_test.exs"
              ])
            else
              []
            end

          ref = make_ref()
          listing = %{row: row, id: ref, items: items, phase: :pending}

          Call.replace_state(ctx.editor, fn state ->
            remote = Remote.track(state.remote, ref, RemoteFiles, {:listing, ref}, row)
            %{state | remote: %{remote | manager: manager, file_listing: listing}}
          end)

          case phase do
            :pending -> nil
            :ready -> {:file_result, ref, {:ok, []}}
            _ -> {:file_result, ref, {:error, :unavailable}}
          end
      end

    {result, [id]}
  end

  @spec hold([atom()], map(), map(), pid()) :: :ok
  def hold(_, _, %{buffer: pid}, pid) do
    receive do
      :release -> :ok
    end
  end

  def hold(_, _, _, _), do: :ok

  @spec deliver(EditorCase.editor_ctx(), t()) :: :ok
  def deliver(%{editor: editor}, {:file_result, ref, result}) do
    case Call.state(editor).shell_runtime.state.modal do
      {:picker, %{picker_ui: %{source: RemoteFileSource, context: %{id: ^ref, phase: :pending}}}} ->
        send(editor, {:remote_result, ref, :editor, result})
        Call.state(editor)
        :ok

      _ ->
        :ok
    end
  end

  def deliver(_, _), do: :ok

  @spec stop(t()) :: :ok
  def stop({:saving, buffer, id}) do
    :telemetry.detach(id)
    if Process.alive?(buffer), do: GenServer.stop(buffer)
    :ok
  end

  def stop(_), do: :ok
end
