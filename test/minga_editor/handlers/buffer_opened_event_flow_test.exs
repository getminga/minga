defmodule MingaEditor.Handlers.BufferOpenedEventFlowTest do
  @moduledoc false

  use ExUnit.Case, async: false

  alias Minga.Buffer
  alias Minga.Events
  alias Minga.Parser.Manager
  alias MingaEditor.Commands
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State.ExtensionSurfaces

  @moduletag :tmp_dir

  describe "foreground buffer-open event flow" do
    test "BufferRegistry foreground open emits one creation event and no registration event", %{
      tmp_dir: tmp_dir
    } do
      Events.subscribe(:buffer_opened)
      path = write_file!(tmp_dir, "registry-open.txt")

      assert {:ok, state} = BufferRegistry.open_file_by_path_result(base_state(), path)
      assert [pid] = Enum.filter(state.workspace.buffers.list, &(Buffer.file_path(&1) == path))

      assert_receive {:minga_event, :buffer_opened,
                      %Events.BufferEvent{buffer: ^pid, path: ^path}}

      refute_receive {:minga_event, :buffer_opened,
                      %Events.BufferEvent{buffer: ^pid, path: ^path}},
                     0
    end

    test "BufferRegistry add initializes parser presentation without router housekeeping" do
      manager_name = Module.concat(__MODULE__, "Parser#{System.unique_integer([:positive])}")

      manager =
        start_supervised!(
          {Minga.Parser.Pool, name: manager_name, parser_path: "/missing/minga-parser"}
        )

      state = TestHelpers.base_state(parser_manager: manager)

      {:ok, buffer} =
        Minga.Buffer.Process.start_link(
          content: "defmodule DirectAdd do\nend\n",
          filetype: :elixir
        )

      new_state = BufferRegistry.add_buffer(state, buffer)

      assert is_integer(Manager.buffer_id(buffer, manager))
      assert Map.has_key?(new_state.parser.highlighting.highlights, buffer)
      refute_receive :setup_highlight, 0
    end

    test "BufferRegistry add retires active completion from the previous buffer in Vim and CUA" do
      alias Minga.Editing.Completion
      alias MingaEditor.CompletionTrigger
      alias MingaEditor.Shell.Traditional.ModalWorkflow
      alias MingaEditor.State.LSP, as: LSPState

      for {model, mode} <- [vim: :insert, cua: :normal] do
        base = TestHelpers.base_state()
        workspace = MingaEditor.Session.State.transition_mode(base.workspace, mode)
        req_ref = make_ref()
        debounce = :erlang.start_timer(60_000, self(), :completion_debounce)

        trigger = %CompletionTrigger{
          phase:
            {:debounced, debounce, [self()], base.workspace.buffers.active, {nil, 0, 0}, {0, 0}}
        }

        completion = Completion.new([%{label: "item_a", insert_text: "item_a"}], {0, 0})

        payload =
          ModalWorkflow.new_completion_payload(nil, completion: completion, trigger: trigger)

        state =
          %{
            base
            | interaction: %{base.interaction | editing_model: model},
              workspace: workspace,
              lsp:
                LSPState.track_completion_result_request(
                  base.lsp,
                  {req_ref, :primary, :pending, self(), base.workspace.buffers.active,
                   {nil, 0, 0}, make_ref(), 1, {0, 0}}
                )
          }
          |> ModalWorkflow.open({:completion, payload})

        assert ModalWorkflow.completion(state) == completion

        {:ok, next_buf} = Minga.Buffer.Process.start_link(content: "second buffer")
        switched = BufferRegistry.add_buffer(state, next_buf)

        assert switched.workspace.buffers.active == next_buf
        assert switched.shell_runtime.state.modal == :none
        assert Process.read_timer(debounce) == false
        assert LSPState.fetch_pending_request(switched.lsp, req_ref) == :error
      end
    end

    test "GUI foreground open emits one creation event and no registration event", %{
      tmp_dir: tmp_dir
    } do
      Events.subscribe(:buffer_opened)
      path = write_file!(tmp_dir, "gui-open.txt")

      state = GuiActionHandler.dispatch(base_state(), {:open_file, path})
      assert [pid] = Enum.filter(state.workspace.buffers.list, &(Buffer.file_path(&1) == path))

      assert_receive {:minga_event, :buffer_opened,
                      %Events.BufferEvent{buffer: ^pid, path: ^path}}

      refute_receive {:minga_event, :buffer_opened,
                      %Events.BufferEvent{buffer: ^pid, path: ^path}},
                     0
    end

    test "existing-buffer foreground registration emits no buffer_opened event", %{
      tmp_dir: tmp_dir
    } do
      registry = start_events_registry()
      :ok = Events.subscribe(:buffer_opened, registry)
      path = write_file!(tmp_dir, "existing.txt")

      assert {:ok, pid} = Commands.start_buffer(path, nil, events_registry: registry)

      assert_receive {:minga_event, :buffer_opened,
                      %Events.BufferEvent{buffer: ^pid, path: ^path}}

      assert {:ok, state} = BufferRegistry.open_file_by_path_result(base_state(registry), path)
      assert pid in state.workspace.buffers.list

      refute_receive {:minga_event, :buffer_opened,
                      %Events.BufferEvent{buffer: ^pid, path: ^path}},
                     0
    end

    test "foreground open error emits no buffer_opened event", %{tmp_dir: tmp_dir} do
      Events.subscribe(:buffer_opened)
      missing_path = Path.join(tmp_dir, "missing.txt") |> Path.expand()

      assert {:error, :enoent} =
               BufferRegistry.open_file_by_path_result(base_state(), missing_path)

      refute_receive {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^missing_path}}, 0
    end
  end

  test "foreground creation uses the editor's private event registry", %{tmp_dir: tmp_dir} do
    registry = start_events_registry()
    parent = self()

    default_observer =
      spawn(fn ->
        :ok = Events.subscribe(:buffer_opened)
        send(parent, {:default_registry_ready, self()})

        receive do
          {:minga_event, :buffer_opened, event} ->
            send(parent, {:default_registry_event, event})

          :assert_quiet ->
            send(parent, {:default_registry_quiet, self()})
        end
      end)

    assert_receive {:default_registry_ready, ^default_observer}
    :ok = Events.subscribe(:buffer_opened, registry)
    path = write_file!(tmp_dir, "private-registry.txt")

    assert {:ok, state} = BufferRegistry.open_file_by_path_result(base_state(registry), path)
    assert [pid] = Enum.filter(state.workspace.buffers.list, &(Buffer.file_path(&1) == path))

    assert_receive {:minga_event, :buffer_opened, %Events.BufferEvent{buffer: ^pid, path: ^path}}
    send(default_observer, :assert_quiet)

    assert_receive {:default_registry_quiet, ^default_observer}

    refute_receive {:default_registry_event, %Events.BufferEvent{buffer: ^pid, path: ^path}}, 0
  end

  defp base_state(events_registry \\ Events.default_registry()) do
    state = TestHelpers.base_state()

    %{
      state
      | extension_surfaces:
          ExtensionSurfaces.install_events_registry(state.extension_surfaces, events_registry)
    }
  end

  defp write_file!(tmp_dir, name) do
    unique_name = "#{System.unique_integer([:positive])}-#{name}"
    path = Path.join(tmp_dir, unique_name) |> Path.expand()
    File.write!(path, "hello")
    path
  end

  defp start_events_registry do
    name = :"buffer_opened_event_flow_#{System.unique_integer([:positive])}"
    start_supervised!({Events, name: name})
    name
  end
end
