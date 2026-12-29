defmodule MingaEditor.Commands.RemoteFiles do
  @moduledoc """
  Commands for browsing and editing remote files in local buffers.

  Remote files edit at local buffer speed and save through Erlang distribution. LSP features are intentionally disabled for these buffers because language servers run on the remote machine, not in the local editor workspace.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Distribution.ConnectionManager
  alias Minga.Language
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Remote
  alias MingaEditor.Remote.Operation
  alias MingaEditor.UI.Picker.RemoteFileSource

  @behaviour Operation

  @type state :: EditorState.t()

  @doc "Opens a picker for remote files on the active remote session's server."
  @spec find_remote_file(state()) :: state()
  def find_remote_file(state) do
    rows =
      Enum.filter(
        ConnectionManager.destinations(state.remote.manager),
        &(&1.status == :connected)
      )

    case MingaEditor.State.Conversations.session(state) do
      pid when is_pid(pid) and node(pid) != node() ->
        case Enum.find(rows, &(&1.node == node(pid))) do
          nil -> NoticeWorkflow.publish(state, "Remote server is not configured")
          row -> open_listing(state, row, state.remote.file_listing)
        end

      _ ->
        case rows do
          [row] ->
            open_listing(state, row, state.remote.file_listing)

          [] ->
            NoticeWorkflow.publish(state, "No connected remote servers")

          _ ->
            NoticeWorkflow.publish(
              state,
              "Open a remote agent session first, or use the remote session picker"
            )
        end
    end
  end

  defp open_listing(state, row, %{row: row, phase: :pending} = pending),
    do: PickerUI.open(state, RemoteFileSource, pending)

  defp open_listing(state, row, previous) do
    items =
      case previous do
        %{row: ^row, items: items} -> items
        _ -> []
      end

    listing = %{row: row, phase: :pending, items: items, id: make_ref()}

    %{state | remote: Remote.put_file_listing(state.remote, listing)}
    |> PickerUI.open(RemoteFileSource, listing)
    |> Operation.start(row, __MODULE__, {:listing, listing.id}, fn ->
      with {:ok, root} <- remote_cwd(row.node),
           :ok <- Minga.Distribution.Work.authorize(row),
           {:ok, paths} <- Minga.Distribution.File.list_files(row.node, root) do
        {:ok, RemoteFileSource.items(row, root, paths, listing.id)}
      else
        _ -> {:error, :unavailable}
      end
    end)
  end

  @doc "Opens a remote file as a local editable buffer backed by remote file I/O."
  @spec open_remote_file(state(), String.t(), String.t()) :: state()
  def open_remote_file(state, server_name, remote_path)
      when is_binary(server_name) and is_binary(remote_path) do
    case ConnectionManager.resolve(server_name, state.remote.manager) do
      {:ok, row} ->
        open_offered_file(state, row, remote_path)

      {:error, :disconnected} ->
        NoticeWorkflow.publish(
          state,
          "Remote server #{server_name} is disconnected"
        )

      {:error, :upgrade_required} ->
        NoticeWorkflow.publish(
          state,
          "Remote server #{server_name} requires an upgrade (run: minga remote upgrade #{server_name})"
        )

      {:error, :not_found} ->
        NoticeWorkflow.publish(
          state,
          "Unknown remote server #{server_name}"
        )
    end
  end

  command(:remote_find_file, "Find file on remote server",
    requires_buffer: false,
    execute: &find_remote_file/1
  )

  @spec open_offered_file(state(), ConnectionManager.destination(), String.t()) :: state()
  def open_offered_file(state, row, path) do
    buffer = Remote.buffer(state.remote, row.name, path)

    cond do
      not ConnectionManager.offered?(row) ->
        NoticeWorkflow.publish(state, "Remote server unavailable")

      is_pid(buffer) and Process.alive?(buffer) ->
        if ConnectionManager.same_consent?(Minga.Buffer.Process.remote_destination(buffer), row) do
          MingaEditor.Commands.BufferManagement.switch_or_add_buffer(state, buffer)
        else
          NoticeWorkflow.publish(
            state,
            "This file is open from an earlier connection. Close it before opening a new copy."
          )
        end

      true ->
        load_offered_file(state, row, path)
    end
  end

  defp load_offered_file(state, row, path) do
    id = make_ref()
    origin = origin(state)
    state = %{state | remote: Remote.put_file_open(state.remote, id)}

    state
    |> NoticeWorkflow.publish("Opening #{Path.basename(path)} on #{row.name}…")
    |> Operation.start(
      row,
      __MODULE__,
      {:open, id, origin, row, path},
      fn ->
        Minga.Buffer.Persistence.load_content({:remote, row.node, path}, path, "", false)
      end,
      key: {:open, path}
    )
  end

  defp origin(state) do
    tab = MingaEditor.Shell.Runtime.active_tab(state.shell_runtime)

    {if(tab, do: tab.id), state.workspace.windows.active, state.workspace.buffers.active,
     state.interaction.generation}
  end

  @doc "Retires only the listing fetched through the disconnected attempt."
  @spec disconnect(state(), ConnectionManager.destination() | nil) :: state()
  def disconnect(%{remote: %{file_listing: %{row: row, id: id}}} = state, row) do
    remote_result(state, {:listing, id}, {:error, :disconnected})
  end

  def disconnect(state, _row), do: state

  @impl true
  @spec remote_result(state(), term(), term()) :: state()
  def remote_result(
        %{remote: %{file_listing: %{id: id} = listing}} = state,
        {:listing, id},
        result
      ) do
    next =
      case result do
        {:ok, items} -> %{listing | phase: :ready, items: items}
        _ -> %{listing | phase: if(listing.items == [], do: :unavailable, else: :stale)}
      end

    state = %{state | remote: Remote.put_file_listing(state.remote, next)}

    case state.shell_runtime.state.modal do
      {:picker, %{picker_ui: %{source: RemoteFileSource, context: %{id: ^id}}}} ->
        state
        |> PickerUI.update_picker(&%{&1 | context: next})
        |> PickerUI.refresh_source(RemoteFileSource)

      _ ->
        state
    end
  end

  def remote_result(%{remote: %{file_open: id}} = state, {:open, id, target, row, path}, result) do
    state = %{state | remote: Remote.put_file_open(state.remote, nil)}

    foreground? =
      origin(state) == target and state.session.pending_quit == nil and
        state.shell_runtime.state.modal == :none

    case result do
      {:error, reason} when foreground? ->
        NoticeWorkflow.publish(state, "Failed to open remote file: #{format_open_error(reason)}")

      {:error, _} ->
        state

      {:ok, _, _, _} ->
        start_remote_buffer(state, row, path, result, foreground?)
    end
  end

  def remote_result(state, _, _), do: state

  defp start_remote_buffer(
         state,
         %{name: server_name, node: remote_node} = row,
         remote_path,
         load,
         foreground?
       ) do
    name = "[#{server_name}] #{Path.basename(remote_path)}"
    filetype = Language.detect_filetype(remote_path)

    case Buffer.start_link(
           file_path: remote_path,
           buffer_name: name,
           filetype: filetype,
           storage: {:remote, remote_node, remote_path},
           remote_destination: row,
           remote_load: load,
           read_only: false,
           buffer_type: :file,
           options_server: state.interaction.options_server
         ) do
      {:ok, buffer} ->
        state =
          if foreground?,
            do: MingaEditor.Handlers.BufferRegistry.add_buffer(state, buffer),
            else: MingaEditor.Handlers.BufferRegistry.add_background_buffer(state, buffer)

        %{state | remote: Remote.put_buffer(state.remote, server_name, remote_path, buffer)}

      {:error, reason} ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          state,
          "Failed to open remote file: #{format_open_error(reason)}"
        )
    end
  end

  @spec remote_cwd(node()) :: {:ok, String.t()} | {:error, String.t()}
  defp remote_cwd(remote_node) do
    {:ok, :erpc.call(remote_node, File, :cwd!, [], 5_000)}
  catch
    :exit, reason -> {:error, "Remote server unavailable: #{inspect(reason)}"}
    :error, {:erpc, _reason} = reason -> {:error, "Remote server unavailable: #{inspect(reason)}"}
  end

  @spec format_open_error(term()) :: String.t()
  defp format_open_error(:file_too_large) do
    "file exceeds the remote edit read limit; set :minga, :remote_read_max_bytes to raise it"
  end

  defp format_open_error(reason), do: inspect(reason)
end
