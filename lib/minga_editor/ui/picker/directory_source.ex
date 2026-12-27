defmodule MingaEditor.UI.Picker.DirectorySource do
  @moduledoc """
  Asynchronous shallow filesystem source for the general file finder.

  Each fetch lists one explicitly named directory. It never recurses, activates a project, changes
  process cwd, or opens a file without confirmation.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Clipboard
  alias Minga.Language
  alias Minga.Language.Devicon
  alias Minga.Log
  alias MingaEditor.Frontend
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.Conversations
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.FilesystemCandidate
  alias MingaEditor.UI.Picker.FilesystemContext
  alias MingaEditor.UI.Picker.FilesystemQuery
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ProjectSource

  @impl true
  @spec title() :: String.t()
  def title, do: "Find file"

  @impl true
  @spec opens_in_window?() :: boolean()
  def opens_in_window?, do: true

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec async?() :: boolean()
  def async?, do: true

  @impl true
  @spec gui_preview?() :: boolean()
  def gui_preview?, do: false

  @impl true
  @spec candidates(MingaEditor.UI.Picker.Context.t()) :: [Item.t()]
  def candidates(context) do
    case async_fetch(context) do
      {:ok, items, _meta} -> items
      {:error, _reason} -> []
    end
  end

  @impl true
  @spec async_fetch(MingaEditor.UI.Picker.Context.t()) ::
          {:ok, [Item.t()], map()} | {:error, String.t()}
  def async_fetch(%{picker_ui: %{context: %FilesystemContext{query: query}}} = ctx) do
    caps = Map.get(ctx, :capabilities)

    file_location_actions? =
      match?(%Capabilities{}, caps) and Capabilities.supports_file_location_actions?(caps)

    with {:ok, directory} <- FilesystemQuery.directory(query) do
      case File.ls(directory) do
        {:ok, names} ->
          items =
            build_items(query, directory, visible_names(names, query), file_location_actions?)

          {:ok, items, %{}}

        {:error, :enoent} ->
          {:ok, [], %{missing_directory: true}}

        {:error, :enotdir} ->
          {:error, "Not a directory: #{directory}"}

        {:error, :eacces} ->
          {:error, "Directory is not readable: #{directory}"}

        {:error, reason} ->
          {:error, "Could not list #{directory}: #{:file.format_error(reason)}"}
      end
    end
  end

  def async_fetch(_context), do: {:error, "Filesystem finder context is unavailable"}

  @doc "Rebinds already loaded entries for a new query over the same directory without I/O."
  @spec rebind([Item.t()], FilesystemQuery.t()) :: [Item.t()]
  def rebind(items, %FilesystemQuery{} = query) when is_list(items) do
    Enum.map(items, &rebind_item(&1, query))
  end

  @doc "Returns whether a candidate belongs to the current filesystem query."
  @spec current_candidate?(FilesystemCandidate.t(), FilesystemContext.t()) :: boolean()
  def current_candidate?(
        %FilesystemCandidate{query_identity: identity, parent_directory: parent_directory},
        %FilesystemContext{
          query: %FilesystemQuery{
            identity: identity,
            resolution: {:browse, parent_directory, _leaf}
          }
        }
      ),
      do: true

  def current_candidate?(%FilesystemCandidate{}, %FilesystemContext{}), do: false

  @doc "Builds the next source context when a directory or parent entry is confirmed."
  @spec navigate(FilesystemCandidate.t(), FilesystemContext.t()) ::
          {:ok, FilesystemContext.t()} | {:error, String.t()}
  def navigate(
        %FilesystemCandidate{kind: :directory, path: path} = candidate,
        %FilesystemContext{query: query} = context
      ) do
    if current_candidate?(candidate, context) do
      {:ok, FilesystemContext.new(FilesystemQuery.for_directory(query.session, path))}
    else
      {:error, "File finder result changed; select the entry again"}
    end
  end

  def navigate(%FilesystemCandidate{}, %FilesystemContext{}),
    do: {:error, "Selected entry is not a directory"}

  @impl true
  @spec selection_disposition(Item.t(), term()) ::
          MingaEditor.UI.Picker.Source.selection_disposition()
  def selection_disposition(
        %Item{id: %FilesystemCandidate{} = candidate},
        %FilesystemContext{} = context
      ) do
    selection_disposition(candidate.kind, candidate, context)
  end

  def selection_disposition(%Item{id: {:next_step, _step}}, _context), do: :accept

  def selection_disposition(%Item{}, _context),
    do: {:reject, "Filesystem finder result is unavailable"}

  @impl true
  @spec empty(Empty.request()) :: Empty.t() | nil
  def empty(%{total: total, context: %FilesystemContext{query: fs_query}}) do
    case fs_query.resolution do
      {:browse, "/", ""} ->
        nil

      {:browse, directory, ""} when total == 0 ->
        display = FilesystemQuery.display_path(fs_query, directory) <> "/"

        %Empty{
          title: "Nothing matches #{Empty.quoted(display)}.",
          why: "Folder #{display} does not exist yet.",
          rows: [Empty.row({:create_dir, directory}, "Create folder #{display}", "new folder")]
        }

      {:browse, _directory, ""} ->
        nil

      {:browse, directory, leaf} ->
        target = Path.join(directory, leaf)
        display = FilesystemQuery.display_path(fs_query, target)
        parent_display = FilesystemQuery.display_path(fs_query, directory)

        why =
          if total == 0,
            do: "Folder #{parent_display} does not exist yet.",
            else: "No entry matches in #{parent_display}."

        %Empty{
          title: "Nothing matches #{Empty.quoted(display)}.",
          why: why,
          rows: [Empty.row({:create_file, target}, "Create #{display}", "new file")]
        }

      {:error, _reason} ->
        nil
    end
  end

  def empty(_request), do: nil

  @doc """
  Completes the highlighted entry into the query without opening anything.

  A directory descends into it, so the query becomes `…/dir/` and lists its entries. A file
  completes the query to the file's path over the same listing.
  """
  @impl true
  @spec complete(Item.t(), term()) :: MingaEditor.UI.Picker.Source.completion()
  def complete(
        %Item{id: %FilesystemCandidate{kind: :directory} = candidate},
        %FilesystemContext{} = context
      ),
      do: navigate(candidate, context)

  def complete(
        %Item{id: %FilesystemCandidate{kind: :file, path: path} = candidate},
        %FilesystemContext{query: query} = context
      ) do
    if current_candidate?(candidate, context) do
      text = FilesystemQuery.display_path(query, path)
      {:ok, FilesystemContext.new(FilesystemQuery.parse(query.session, text))}
    else
      {:error, "File finder result changed; select the entry again"}
    end
  end

  def complete(%Item{}, _context), do: {:error, "Filesystem finder result is unavailable"}

  @impl true
  @spec on_select(Item.t(), MingaEditor.State.t()) :: MingaEditor.State.t()
  def on_select(%Item{id: {:next_step, {:create_file, path}}}, state),
    do: create_file(state, path)

  def on_select(%Item{id: {:next_step, {:create_dir, path}}}, state),
    do: create_dir(state, path)

  def on_select(%Item{} = item, state) do
    case open(item, state) do
      {:ok, new_state} -> new_state
      {:error, new_state, _message} -> new_state
    end
  end

  @conversation_unavailable "Conversation is no longer available"
  @context_unavailable "Filesystem finder context is unavailable"

  @doc "Returns whether the conversation that opened this filesystem finder still holds focus."
  @spec origin_current?(FilesystemContext.t() | term(), MingaEditor.State.t()) :: boolean()
  def origin_current?(
        %FilesystemContext{query: %FilesystemQuery{session: %{conversation_origin: origin}}},
        state
      )
      when is_binary(origin),
      do: Conversations.focused_id(state) == origin

  def origin_current?(
        %FilesystemContext{query: %FilesystemQuery{session: %{conversation_origin: nil}}},
        _state
      ),
      do: true

  def origin_current?(_context, _state), do: false

  @doc "Closes the filesystem finder when focus leaves its originating conversation."
  @spec dismiss_if_stale(MingaEditor.State.t()) :: MingaEditor.State.t()
  def dismiss_if_stale(
        %MingaEditor.State{
          shell_runtime: %{
            state: %{
              modal: {:picker, %{picker_ui: %{source: __MODULE__, context: context}}}
            }
          }
        } = state
      ) do
    if origin_current?(context, state), do: state, else: MingaEditor.PickerUI.close(state)
  end

  def dismiss_if_stale(%MingaEditor.State{} = state), do: state

  @doc "Opens a current file candidate through the normal buffer authority."
  @spec open(Item.t(), MingaEditor.State.t()) ::
          {:ok, MingaEditor.State.t()} | {:error, MingaEditor.State.t(), String.t()}
  def open(%Item{id: %FilesystemCandidate{kind: :file} = candidate}, state) do
    case picker_context(state) do
      %FilesystemContext{} = context ->
        if origin_current?(context, state),
          do: resolve_and_open(candidate, state),
          else:
            {:error, publish_open_error(state, @conversation_unavailable),
             @conversation_unavailable}

      _missing_context ->
        {:error, publish_open_error(state, @context_unavailable), @context_unavailable}
    end
  end

  def open(%Item{}, state),
    do: {:error, state, "Selected entry is not a file"}

  @doc "Opens an already-authorized file candidate after `open_in_split` has split the window."
  @spec open_split(Item.t(), MingaEditor.State.t(), FilesystemContext.t()) ::
          {:ok, MingaEditor.State.t()} | {:error, MingaEditor.State.t(), String.t()}
  def open_split(
        %Item{id: %FilesystemCandidate{kind: :file} = candidate},
        state,
        %FilesystemContext{}
      ) do
    resolve_and_open(candidate, state)
  end

  def open_split(%Item{}, state, %FilesystemContext{}),
    do: {:error, state, "Selected entry is not a file"}

  @spec resolve_and_open(FilesystemCandidate.t(), MingaEditor.State.t()) ::
          {:ok, MingaEditor.State.t()} | {:error, MingaEditor.State.t(), String.t()}
  defp resolve_and_open(candidate, state) do
    case FilesystemCandidate.resolve_file(candidate) do
      {:ok, canonical_path} ->
        open_canonical_file(state, candidate.path, canonical_path)

      {:error, reason} ->
        message = "Could not open #{candidate.path}: #{format_reason(reason)}"
        {:error, publish_open_error(state, message), message}
    end
  end

  @spec picker_context(MingaEditor.State.t()) :: term()
  defp picker_context(%{
         shell_runtime: %{state: %{modal: {:picker, %{picker_ui: %{context: ctx}}}}}
       }),
       do: ctx

  defp picker_context(_state), do: nil

  @spec open_canonical_file(MingaEditor.State.t(), String.t(), String.t()) ::
          {:ok, MingaEditor.State.t()} | {:error, MingaEditor.State.t(), String.t()}
  defp open_canonical_file(state, selected_path, canonical_path) do
    opts = [existing_target: :tab, start_opts: [history_attribution: :caller_managed]]

    case MingaEditor.Handlers.BufferRegistry.open_or_activate_path(state, canonical_path, opts) do
      {:ok, new_state, _pid, _status} ->
        {:ok, new_state}

      {:error, reason} ->
        message = "Could not open #{selected_path}: #{format_reason(reason)}"
        {:error, publish_open_error(state, message), message}
    end
  end

  @impl true
  @spec on_open_split(Item.t(), MingaEditor.State.t()) :: MingaEditor.State.t()
  def on_open_split(%Item{id: %FilesystemCandidate{kind: :file} = candidate}, state) do
    case FilesystemCandidate.resolve_file(candidate) do
      {:ok, canonical_path} ->
        BufferRegistry.open_path_in_focused_window(state, canonical_path)

      {:error, reason} ->
        publish_open_error(state, "Could not open #{candidate.path}: #{format_reason(reason)}")
    end
  end

  def on_open_split(item, state), do: on_select(item, state)

  @impl true
  @spec actions(Item.t()) :: [MingaEditor.UI.Picker.Source.action_entry()]
  def actions(%Item{id: %FilesystemCandidate{kind: :directory}, meta: meta}) do
    reveal =
      if Map.get(meta, :file_location_actions?, false),
        do: [{ProjectSource.reveal_label(), :reveal}],
        else: []

    [
      {"Open folder", :open},
      {"Copy path", :copy_path},
      {"Copy relative path", :copy_relative}
    ] ++ reveal
  end

  def actions(%Item{id: %FilesystemCandidate{kind: :file}, meta: meta}) do
    reveal =
      if Map.get(meta, :file_location_actions?, false),
        do: [{ProjectSource.reveal_label(), :reveal}],
        else: []

    [
      {"Open", :open},
      {"Open in split", :open_split},
      {"Copy path", :copy_path},
      {"Copy relative path", :copy_relative}
    ] ++ reveal
  end

  def actions(%Item{}), do: []

  @impl true
  @spec on_action(term(), Item.t(), MingaEditor.State.t()) :: MingaEditor.State.t()
  def on_action(:open, item, state), do: on_select(item, state)

  def on_action(
        :open_split,
        %Item{id: %FilesystemCandidate{kind: :file} = candidate} = item,
        state
      ) do
    case FilesystemCandidate.resolve_file(candidate) do
      {:ok, _canonical_path} ->
        state
        |> MingaEditor.UI.Picker.Source.split_vertical_focused()
        |> then(&on_open_split(item, &1))

      {:error, reason} ->
        publish_open_error(state, "Could not open #{candidate.path}: #{format_reason(reason)}")
    end
  end

  def on_action(:open_split, item, state), do: on_select(item, state)

  def on_action(:copy_path, %Item{id: %FilesystemCandidate{path: path}}, state) do
    Clipboard.write_async(path)
    NoticeWorkflow.publish(state, "Copied #{path}")
  end

  def on_action(:copy_relative, %Item{id: %FilesystemCandidate{path: path}}, state) do
    rel =
      case MingaEditor.Session.State.project_root(state.workspace) do
        root when is_binary(root) and root != "" -> Path.relative_to(path, root)
        _ -> path
      end

    Clipboard.write_async(rel)
    NoticeWorkflow.publish(state, "Copied #{rel}")
  end

  def on_action(:reveal, %Item{id: %FilesystemCandidate{path: path}}, state) do
    if Capabilities.supports_file_location_actions?(state.frontend.capabilities) and
         state.frontend.port_manager do
      Frontend.send_commands(state.frontend.port_manager, [
        Protocol.encode_file_location_action(:reveal, path)
      ])
    end

    state
  end

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: MingaEditor.UI.Picker.Source.action_disposition()
  def action_disposition(action, _item) when action in [:copy_path, :copy_relative, :reveal],
    do: :stay_open

  def action_disposition(_action, _item), do: :close

  @spec create_file(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
  defp create_file(state, path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        open_created_file(state, path)

      {:ok, %File.Stat{}} ->
        NoticeWorkflow.publish(state, "#{path} is not a file")

      {:error, :enoent} ->
        create_new_file(state, path)

      {:error, reason} ->
        could_not_create(state, path, reason)
    end
  end

  @spec create_new_file(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
  defp create_new_file(state, path) do
    backend = state.interaction.file_tree_new_file_backend

    with :ok <- backend.mkdir_p(Path.dirname(path)),
         :ok <- backend.touch(path) do
      open_created_file(state, path)
    else
      {:error, reason} -> could_not_create(state, path, reason)
    end
  end

  @spec open_created_file(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
  defp open_created_file(state, path) do
    case open_canonical_file(state, path, path) do
      {:ok, new_state} -> new_state
      {:error, new_state, _message} -> new_state
    end
  end

  @spec create_dir(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
  defp create_dir(state, path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        NoticeWorkflow.publish(state, "Folder already exists: #{path}")

      {:ok, %File.Stat{}} ->
        NoticeWorkflow.publish(state, "#{path} is not a folder")

      {:error, :enoent} ->
        backend = state.interaction.file_tree_new_file_backend

        case backend.mkdir_p(path) do
          :ok -> NoticeWorkflow.publish(state, "Created folder #{path}")
          {:error, reason} -> could_not_create_dir(state, path, reason)
        end

      {:error, reason} ->
        could_not_create_dir(state, path, reason)
    end
  end

  @spec could_not_create(MingaEditor.State.t(), String.t(), term()) :: MingaEditor.State.t()
  defp could_not_create(state, path, reason) do
    Log.warning(:editor, "Could not create #{path}: #{inspect(reason)}")
    NoticeWorkflow.publish(state, "Could not create #{path}")
  end

  @spec could_not_create_dir(MingaEditor.State.t(), String.t(), term()) :: MingaEditor.State.t()
  defp could_not_create_dir(state, path, reason) do
    Log.warning(:editor, "Could not create folder #{path}: #{inspect(reason)}")
    NoticeWorkflow.publish(state, "Could not create folder #{path}")
  end

  @spec visible_names([String.t()], FilesystemQuery.t()) :: [String.t()]
  defp visible_names(names, query) do
    exact_leaf = FilesystemQuery.filter_text(query)

    Enum.reject(names, fn name ->
      String.starts_with?(name, ".") and name != exact_leaf
    end)
  end

  @spec build_items(FilesystemQuery.t(), String.t(), [String.t()], boolean()) :: [Item.t()]
  defp build_items(query, directory, names, gui?) do
    children =
      names
      |> Enum.flat_map(&build_child(query, directory, &1, gui?))
      |> Enum.sort_by(&sort_key/1)

    parent_item(query, directory, gui?) ++ children
  end

  @spec build_child(FilesystemQuery.t(), String.t(), String.t(), boolean()) :: [Item.t()]
  defp build_child(query, directory, name, gui?) do
    path = Path.join(directory, name)

    case File.stat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        [item(query, directory, path, name, :directory, gui?)]

      {:ok, %File.Stat{type: :regular}} ->
        [item(query, directory, path, name, :file, gui?)]

      {:ok, %File.Stat{}} ->
        []

      {:error, _reason} ->
        []
    end
  end

  @spec parent_item(FilesystemQuery.t(), String.t(), boolean()) :: [Item.t()]
  defp parent_item(_query, "/", _gui?), do: []

  defp parent_item(query, directory, gui?) do
    [item(query, directory, Path.dirname(directory), "..", :directory, gui?)]
  end

  @spec item(
          FilesystemQuery.t(),
          String.t(),
          String.t(),
          String.t(),
          FilesystemCandidate.kind(),
          boolean()
        ) ::
          Item.t()
  defp item(query, directory, path, name, kind, gui?) do
    candidate = FilesystemCandidate.new(query.identity, directory, path, kind)
    {icon, color} = icon(kind, name)

    %Item{
      id: candidate,
      label: "#{icon} #{name}",
      description: "",
      icon_color: color,
      search_text: name,
      meta: %{filesystem_kind: kind, file_location_actions?: gui?}
    }
  end

  @spec rebind_item(Item.t(), FilesystemQuery.t()) :: Item.t()
  defp rebind_item(%Item{id: %FilesystemCandidate{} = candidate} = item, query) do
    rebound = FilesystemCandidate.rebind(candidate, query.identity)
    %{item | id: rebound}
  end

  defp rebind_item(%Item{} = item, _query), do: item

  @spec icon(FilesystemCandidate.kind(), String.t()) :: {String.t(), non_neg_integer()}
  defp icon(:directory, _name), do: {"󰉋", 0x61AFEF}
  defp icon(:file, name), do: Devicon.icon_and_color(Language.detect_filetype(name))

  @spec sort_key(Item.t()) :: {non_neg_integer(), String.t()}
  defp sort_key(%Item{id: %FilesystemCandidate{kind: :directory}, search_text: name}),
    do: {0, String.downcase(name)}

  defp sort_key(%Item{search_text: name}), do: {1, String.downcase(name)}

  @spec publish_open_error(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
  defp publish_open_error(state, message),
    do: MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, message)

  @spec format_reason(term()) :: String.t()
  defp format_reason(:enoent), do: "file does not exist"
  defp format_reason(:eacces), do: "file is not readable"
  defp format_reason(:eisdir), do: "entry is now a directory"
  defp format_reason(reason), do: inspect(reason)

  @spec selection_disposition(
          FilesystemCandidate.kind(),
          FilesystemCandidate.t(),
          FilesystemContext.t()
        ) :: MingaEditor.UI.Picker.Source.selection_disposition()
  defp selection_disposition(:file, candidate, context) do
    if current_candidate?(candidate, context),
      do: :accept,
      else: {:reject, "File finder result changed; select the entry again"}
  end

  defp selection_disposition(:directory, candidate, context) do
    case navigate(candidate, context) do
      {:ok, next_context} -> {:stay_open, next_context}
      {:error, message} -> {:reject, message}
    end
  end
end
