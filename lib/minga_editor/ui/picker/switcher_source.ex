defmodule MingaEditor.UI.Picker.SwitcherSource do
  @moduledoc """
  The `SPC ,` switcher: one "Find file" list with the pinned files, the changed files (your unsaved edits, and Minga's unreviewed changes grouped by task) and the recent files first, then the rest of the project.

  `MingaEditor.UI.Picker.SwitcherSections` decides which row goes in which section. This module reads the facts it needs (the pins, the open buffers of every tab, the tasks' unreviewed changes in those buffers, the project service's recent visits and file inventory) and opens what the user picks.

  Rows are files wherever they come from: a pinned, changed or recent row is `{:file, absolute_path}`, a buffer without a file is `{:buffer, pid}`, and the rest are the project file rows of `MingaEditor.UI.Picker.FileSource`, which this source hands back to it. `↩` opens the file the way every file opens, `⌃V` shows it in a split of the current window, and `⌃T` pins or unpins it.

  Minga's changes come from the review state the open buffers hold today (`Minga.Buffer.minga_changes/2`), for the tasks the editor follows.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias Minga.Clipboard
  alias Minga.Language
  alias Minga.Language.Devicon
  alias Minga.Project.Root
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.PinWorkflow
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.Pins
  alias MingaEditor.UI.Picker.BufferSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.Source
  alias MingaEditor.UI.Picker.SwitcherNextSteps
  alias MingaEditor.UI.Picker.SwitcherSections

  @impl true
  @spec title() :: String.t()
  def title, do: "Find file"

  @impl true
  @spec async?() :: boolean()
  def async?, do: true

  @impl true
  @spec preview?() :: boolean()
  def preview?, do: false

  @impl true
  @spec gui_preview?() :: boolean()
  def gui_preview?, do: false

  @impl true
  @spec opens_in_window?() :: boolean()
  def opens_in_window?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{} = ctx), do: rows(ctx, project_files(ctx))

  @doc """
  Lists the sections and the project's files.

  The sections never depend on the project inventory: while it is loading, or when the editor has no project, the pinned, changed and recent rows are still listed.

  A fetch that read the project's files reports what it covered as `:file_scope` (the root, the file count and whether ignored files were in it), so a query that matches nothing can say exactly what was searched. The "Search ignored files too" retry opens the switcher with `include_ignored: true`, which lists the project's files with the ones its ignore rules name instead of the cached inventory.
  """
  @impl true
  @spec async_fetch(Context.t()) :: {:ok, [Item.t()], map()} | {:error, String.t()}
  def async_fetch(%Context{} = ctx) do
    case fetch_project_files(ctx) do
      {:ok, files, meta} ->
        {:ok, rows(ctx, files), Map.put(meta, :file_scope, coverage(ctx, files))}

      {:error, message} ->
        sections_or_error(rows(ctx, []), message, failed_scan(ctx))
    end
  end

  @doc "The fetch identity of the project the switcher was opened in, the same as Find file's."
  @spec fetch_identity(Context.t()) :: term() | nil
  def fetch_identity(%Context{} = ctx), do: FileSource.fetch_identity(ctx)

  @doc """
  Returns whether a completed fetch still belongs to the project the switcher was opened in.

  Rows with the project's files are checked as Find file checks them. Rows of the sections alone carry no activation, so they are current while the switcher's project still is.
  """
  @spec current_fetch?(term() | nil, Source.fetch_meta() | nil, GenServer.server()) :: boolean()
  def current_fetch?(identity, %{status: _message} = meta, project)
      when map_size(meta) == 1 or (map_size(meta) == 2 and is_map_key(meta, :file_scope_error)),
      do: FileSource.current_fetch?(identity, nil, project)

  def current_fetch?(identity, meta, project),
    do: FileSource.current_fetch?(identity, meta, project)

  @spec project_files(Context.t()) :: [Item.t()]
  defp project_files(ctx) do
    case fetch_project_files(ctx) do
      {:ok, files, _meta} -> files
      {:error, _message} -> []
    end
  end

  # Without a project the switcher lists only its sections, so it never asks for the project's files.
  @spec fetch_project_files(Context.t()) :: {:ok, [Item.t()], map()} | {:error, String.t()}
  defp fetch_project_files(
         %Context{picker_ui: %{context: %{find_file_session: _, include_ignored: true}}} = ctx
       ),
       do: FileSource.async_fetch_with_ignored(ctx)

  defp fetch_project_files(%Context{picker_ui: %{context: %{find_file_session: _session}}} = ctx),
    do: FileSource.async_fetch(ctx)

  defp fetch_project_files(%Context{picker_ui: %{context: %{project_error: message}}})
       when is_binary(message),
       do: {:error, message}

  defp fetch_project_files(%Context{}),
    do: {:error, SwitcherNextSteps.no_project_message()}

  @spec coverage(Context.t(), [Item.t()]) :: SwitcherNextSteps.coverage()
  defp coverage(
         %Context{picker_ui: %{context: %{find_file_session: session} = context}} = ctx,
         files
       ) do
    ignored =
      cond do
        Map.get(context, :include_ignored) == true -> :included
        skips_ignored?(ctx.project_server) -> :skipped
        true -> :all
      end

    %{root: session.project_root, files: length(files), ignored: ignored}
  end

  @spec skips_ignored?(GenServer.server()) :: boolean()
  defp skips_ignored?(project) do
    Minga.Project.inventory_skips_ignored?(project)
  catch
    :exit, _ -> false
  end

  # Which project scan failed, so a miss can say so: the cached inventory or the rescan with ignored files.
  # Without a project there is no scan to report.
  @spec failed_scan(Context.t()) :: :inventory | :with_ignored | nil
  defp failed_scan(%Context{
         picker_ui: %{context: %{find_file_session: _, include_ignored: true}}
       }),
       do: :with_ignored

  defp failed_scan(%Context{picker_ui: %{context: %{find_file_session: _session}}}),
    do: :inventory

  defp failed_scan(%Context{}), do: nil

  # Rows of the sections alone carry no activation; `current_fetch?/3` checks them against the switcher's project.
  @spec sections_or_error([Item.t()], String.t(), :inventory | :with_ignored | nil) ::
          {:ok, [Item.t()], map()} | {:error, String.t()}
  defp sections_or_error([], message, _scan), do: {:error, message}
  defp sections_or_error(rows, message, nil), do: {:ok, rows, %{status: message}}

  defp sections_or_error(rows, message, scan),
    do: {:ok, rows, %{status: message, file_scope_error: {scan, message}}}

  @spec rows(Context.t(), [Item.t()]) :: [Item.t()]
  defp rows(%Context{pins: pins, project_root: root} = ctx, files) do
    root = root && canonical(root)
    pinned = Enum.map(Pins.paths(pins), &canonical/1)
    buffers = open_buffers(ctx)

    SwitcherSections.build(%{
      root: root,
      pins: pinned,
      buffers: buffers,
      minga: minga_changes(ctx.tasks, buffers),
      recent: recent_visits(ctx, root),
      missing: pinned |> Enum.reject(&File.regular?/1) |> MapSet.new(),
      files: files,
      now: System.system_time(:second)
    })
  end

  @spec open_buffers(Context.t()) :: [SwitcherSections.buffer()]
  defp open_buffers(%Context{open_buffers: pids}) do
    for pid <- pids, info = listing_info(pid), listed?(info) do
      %{
        pid: pid,
        path: info.file_path && canonical(info.file_path),
        name: info.name || Path.basename(info.file_path || "[no file]"),
        dirty?: info.dirty
      }
    end
  end

  @spec listing_info(pid()) :: Buffer.listing_info() | nil
  defp listing_info(pid) do
    Buffer.listing_info(pid)
  catch
    :exit, _ -> nil
  end

  # Special buffers (`*Messages*` and the like) belong to `SPC b B`, not to a list of files.
  @spec listed?(Buffer.listing_info()) :: boolean()
  defp listed?(%{unlisted: true}), do: false
  defp listed?(%{name: "*" <> _ = name}), do: not String.ends_with?(name, "*")
  defp listed?(_info), do: true

  # The files each task changed that are still unreviewed, from the open buffers' review state.
  @spec minga_changes([Context.task()], [SwitcherSections.buffer()]) ::
          [SwitcherSections.minga_changes()]
  defp minga_changes([], _buffers), do: []

  defp minga_changes(tasks, buffers) do
    files = for %{path: path, pid: pid} <- buffers, is_binary(path), do: {path, pid}

    for task <- tasks,
        changed = changed_files(task.id, files),
        changed != [] do
      %{task: task, files: changed}
    end
  end

  @spec changed_files(String.t(), [{String.t(), pid()}]) :: [{String.t(), pos_integer()}]
  defp changed_files(task_id, files) do
    for {path, pid} <- files,
        count = change_count(pid, task_id),
        count > 0,
        do: {path, count}
  end

  @spec change_count(pid(), String.t()) :: non_neg_integer()
  defp change_count(pid, task_id) do
    pid |> Buffer.minga_changes(task_id) |> length()
  catch
    :exit, _ -> 0
  end

  # One spelling per file, so a file opened through a symlinked path and through its target is listed once.
  # Buffers are keyed the same way (`Minga.Buffer.pid_for_file/1`).
  @spec canonical(String.t()) :: String.t()
  defp canonical(path) do
    case Root.canonical_path(path) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> Path.expand(path)
    end
  end

  @spec recent_visits(Context.t(), String.t() | nil) :: [{String.t(), non_neg_integer() | nil}]
  defp recent_visits(_ctx, nil), do: []

  defp recent_visits(%Context{project_server: server}, root) do
    for {relative, at} <- Minga.Project.recent_visits(server), do: {Path.join(root, relative), at}
  catch
    :exit, _ -> []
  end

  @impl true
  @spec enrich([Item.t()]) :: [Item.t()]
  def enrich(items), do: Enum.map(items, &enrich_item/1)

  @spec enrich_item(Item.t()) :: Item.t()
  defp enrich_item(%Item{id: %ProjectFileCandidate{}} = item) do
    [enriched] = FileSource.enrich([item])
    enriched
  end

  defp enrich_item(%Item{id: {:next_step, _step}} = item), do: item

  defp enrich_item(%Item{label: label} = item) do
    {icon, color} = label |> Language.detect_filetype() |> Devicon.icon_and_color()
    %{item | label: "#{icon} #{label}", icon_color: color}
  end

  @impl true
  @spec empty(Empty.request()) :: Empty.t() | nil
  def empty(%{query: query, context: %{file_scope: coverage} = context}),
    do: SwitcherNextSteps.switcher_empty(query, {:project, coverage}, create_folder(context))

  def empty(%{
        query: query,
        total: total,
        context: %{find_file_session: session, file_scope_error: {scan, message}} = context
      }),
      do:
        SwitcherNextSteps.switcher_empty(
          query,
          {:failed, total, session.project_root, scan, message},
          create_folder(context)
        )

  def empty(%{query: query, total: total, context: %{find_file_session: session} = context}),
    do:
      SwitcherNextSteps.switcher_empty(
        query,
        {:listed, total, session.project_root, :project},
        create_folder(context)
      )

  def empty(%{query: query, total: total, context: %{project_error: message}}),
    do: SwitcherNextSteps.switcher_empty(query, {:listed, total, nil, {:unavailable, message}})

  def empty(%{query: query, total: total}),
    do: SwitcherNextSteps.switcher_empty(query, {:listed, total, nil, :projectless})

  @spec create_folder(map()) :: String.t()
  defp create_folder(%{create_folder: folder}) when is_binary(folder), do: folder
  defp create_folder(_context), do: ""

  # The rescan reopens the switcher over the same drawer, so the drawer keeps its focus for Escape to restore.
  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:next_step, {:search_ignored, _query}}} = item, state),
    do: SwitcherNextSteps.run(item, state)

  def on_select(%Item{} = item, state), do: select(item, focus_source(state))

  @spec select(Item.t(), term()) :: term()
  defp select(%Item{id: {:next_step, _step}} = item, state),
    do: SwitcherNextSteps.run(item, state)

  defp select(%Item{id: %ProjectFileCandidate{}} = item, state),
    do: FileSource.on_select(item, state)

  defp select(%Item{id: {:buffer, _pid}} = item, state), do: BufferSource.on_select(item, state)

  # Reuse the already-open buffer; otherwise open the exact file path.
  defp select(%Item{id: {:file, path}}, state) do
    case open_buffer(state, path) do
      pid when is_pid(pid) ->
        record_visit(state, path)
        BufferSource.on_select(%Item{id: {:buffer, pid}, label: Path.basename(path)}, state)

      nil ->
        open_path(state, path)
    end
  end

  @impl true
  @spec on_open_split(Item.t(), term()) :: term()
  def on_open_split(%Item{} = item, state), do: split(item, focus_source(state))

  @spec split(Item.t(), term()) :: term()
  defp split(%Item{id: {:buffer, _pid}} = item, state),
    do: BufferSource.on_select(item, state)

  defp split(%Item{} = item, state) do
    with path when is_binary(path) <- pin_path(item),
         nil <- open_buffer(state, path) do
      BufferRegistry.open_path_in_focused_window(state, path)
    else
      nil -> state
      pid when is_pid(pid) -> BufferSource.on_select(%Item{id: {:buffer, pid}, label: ""}, state)
    end
  end

  @spec focus_source(term()) :: term()
  defp focus_source(state),
    do: %{state | shell_runtime: Runtime.blur_drawer(state.shell_runtime)}

  @impl true
  @spec selection_disposition(Item.t(), term()) :: Source.selection_disposition()
  def selection_disposition(%Item{id: %ProjectFileCandidate{}} = item, project),
    do: FileSource.selection_disposition(item, project)

  def selection_disposition(%Item{}, _project), do: :accept

  @impl true
  @spec pin_path(Item.t()) :: String.t() | nil
  def pin_path(%Item{id: {:file, path}}), do: path

  def pin_path(%Item{id: %ProjectFileCandidate{} = candidate}),
    do: SwitcherSections.candidate_path(candidate)

  def pin_path(%Item{}), do: nil

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: {:buffer, _pid}}) do
    [{"Open", :open}, {"Open in a split", :open_split}, {"Close buffer", :kill}]
  end

  def actions(%Item{id: {:next_step, _step}}), do: []

  def actions(%Item{group: group}) do
    pin = if group == SwitcherSections.pinned_group(), do: "Unpin", else: "Pin"

    [
      {"Open", :open},
      {"Open in a split", :open_split},
      {pin, :toggle_pin},
      {"Copy relative path", :copy_relative}
    ]
  end

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(:open, item, state), do: on_select(item, state)

  def on_action(:open_split, item, state) do
    state
    |> Source.split_vertical_focused()
    |> then(&on_open_split(item, &1))
  end

  def on_action(:toggle_pin, item, state) do
    case pin_path(item) do
      nil -> state
      path -> state |> PinWorkflow.toggle(path) |> MingaEditor.PickerUI.refresh_items()
    end
  end

  def on_action(:kill, %Item{id: {:buffer, pid}}, state) when is_pid(pid) do
    case BufferRegistry.close_if_clean(state, pid) do
      {:ok, closed} ->
        MingaEditor.PickerUI.refresh_items(closed)

      {:error, :unsaved_changes} ->
        NoticeWorkflow.publish(state, "Could not close buffer: save unsaved changes first")

      {:error, :persistent} ->
        NoticeWorkflow.publish(state, "Could not close buffer: persistent buffers stay open")

      {:error, _reason} ->
        state
    end
  end

  def on_action(:copy_relative, %Item{id: %ProjectFileCandidate{path: path}}, state) do
    Clipboard.write_async(path)
    NoticeWorkflow.publish(state, "Copied #{path}")
  end

  def on_action(:copy_relative, %Item{id: {:file, path}}, state) do
    rel =
      case MingaEditor.Session.State.project_root(state.workspace) do
        root when is_binary(root) and root != "" -> Path.relative_to(path, root)
        _ -> path
      end

    Clipboard.write_async(rel)
    NoticeWorkflow.publish(state, "Copied #{rel}")
  end

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: Source.action_disposition()
  def action_disposition(action, _item) when action in [:toggle_pin, :kill, :copy_relative],
    do: :stay_open

  def action_disposition(_action, _item), do: :close

  @spec open_buffer(term(), String.t()) :: pid() | nil
  defp open_buffer(state, path) do
    case Buffer.pid_for_file(path) do
      {:ok, pid} -> if BufferRegistry.buffer_tracked?(state, pid), do: pid
      :not_found -> nil
    end
  end

  @spec open_path(term(), String.t()) :: term()
  defp open_path(state, path) do
    opts = [
      existing_target: :tab,
      start_opts: [history_attribution: :caller_managed]
    ]

    case BufferRegistry.open_or_activate_path(state, path, opts) do
      {:ok, new_state, _pid, _status} ->
        record_visit(state, path)
        new_state

      {:error, _reason} ->
        publish_open_error(state, path)
    end
  end

  @spec record_visit(term(), String.t()) :: :ok
  defp record_visit(state, path) do
    Minga.Project.record_file(state.interaction.project_server, path)
  catch
    :exit, _ -> :ok
  end

  @spec publish_open_error(term(), String.t()) :: term()
  defp publish_open_error(state, path) do
    state
    |> MingaEditor.Input.Ordered.picker_failed()
    |> NoticeWorkflow.publish("Could not open #{Path.basename(path)}")
  end
end
