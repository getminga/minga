defmodule MingaEditor.State.Launchpad do
  @moduledoc """
  State for the project home, `*home*` (#4056, #6093): the resting view Minga opens on when there is nothing to restore.

  The home describes where you are (`:project`, `:folder`, or `:outside`), owns the prompt composer state (`composer_focused?`, `composer_text`), and holds snapshotted projects/files/git metadata. Vim launches in list navigation (`composer_focused?: false`; `i` focuses the composer). CUA launches with the composer focused (`composer_focused?: true`; `Tab` toggles focus and `Esc` blurs to the list).

  Filesystem, git and project data are snapshotted once when the home is entered, so the render builder stays pure and frame builds never touch the filesystem. Minga's tasks are live: callers pass the current task ids to the focus functions, and the builder reads them from the frame.

  This module owns focus movement and composer draft transitions; activation and submission semantics live in `MingaEditor.Commands.Launchpad` so both frontends behave identically.
  """

  alias Minga.Git.Repo, as: GitRepo
  alias Minga.Project.Detector
  alias Minga.RenderModel.UI.EmptyState
  alias MingaEditor.State.Conversation

  @max_rows EmptyState.max_primary_rows()
  @max_composer_bytes EmptyState.max_composer_bytes()
  @max_recent_chats EmptyState.max_recent_chats()

  @typedoc "Where the home was opened: a marked project, a plain folder used as the root, or no root at all."
  @type place :: :project | :folder | :outside

  @typedoc "Git state for the project header, from the cached repository status."
  @type git :: %{
          optional(:last_commit_at) => integer(),
          branch: String.t(),
          changed: non_neg_integer() | nil
        }

  @typedoc "Optional override for a recent chat row (used by tests and Storyboard fixtures)."
  @type chat_override :: %{
          required(:id) => String.t(),
          required(:label) => String.t(),
          optional(:live_state) => :none | :needs_you | :working | :done,
          optional(:group) => :none | :active | :earlier,
          optional(:is_scratch?) => boolean(),
          optional(:target_label) => String.t(),
          optional(:recency_label) => String.t(),
          optional(:snippet) => String.t()
        }

  @typedoc "Optional provider/model summary override (used by tests and Storyboard fixtures)."
  @type home_overrides :: %{
          optional(:provider_status) => :none | :connected | :installing,
          optional(:model_label) => String.t(),
          optional(:thinking_label) => String.t(),
          optional(:installing_label) => String.t(),
          optional(:review_count) => non_neg_integer(),
          optional(:recent_chats) => [chat_override()],
          optional(:file_meta) => %{optional(String.t()) => map()},
          optional(:project_meta) => %{optional(String.t()) => map()}
        }

  @type t :: %__MODULE__{
          place: place(),
          root: String.t() | nil,
          canonical_root: String.t() | nil,
          root_git_root: String.t() | nil,
          launch_directory: String.t(),
          git: git() | nil,
          git_statuses: %{String.t() => String.t()},
          git_status_roots: %{String.t() => String.t()},
          recents: [String.t()],
          canonical_recents: %{String.t() => String.t()},
          recent_visits: %{String.t() => non_neg_integer() | nil},
          projects: [String.t()],
          canonical_projects: %{String.t() => String.t()},
          project_visits: %{String.t() => non_neg_integer() | nil},
          project_git: %{String.t() => git()},
          project_git_roots: %{String.t() => String.t()},
          focused_id: String.t() | nil,
          composer_focused?: boolean(),
          composer_text: String.t(),
          pending_g?: boolean(),
          waiting: MapSet.t(String.t()),
          snapshot_ref: reference() | nil,
          overrides: home_overrides()
        }

  defstruct place: :outside,
            root: nil,
            canonical_root: nil,
            root_git_root: nil,
            launch_directory: "",
            git: nil,
            git_statuses: %{},
            git_status_roots: %{},
            recents: [],
            canonical_recents: %{},
            recent_visits: %{},
            projects: [],
            canonical_projects: %{},
            project_visits: %{},
            project_git: %{},
            project_git_roots: %{},
            focused_id: nil,
            composer_focused?: false,
            composer_text: "",
            pending_g?: false,
            waiting: MapSet.new(),
            snapshot_ref: nil,
            overrides: %{}

  @known_home_actions [
    :project_new,
    :project_switch,
    :project_add,
    :find_file,
    :project_find_file,
    :toggle_file_tree,
    :git_status,
    :task_review,
    :agent_session_history,
    :agent_pick_model,
    :agent_new_task
  ]

  @doc """
  Builds the home by snapshotting project, git and recent data.

  Options: `:project_root` (nil outside a project), `:project_server`, `:events_registry`, `:editing_model` (`:vim` or `:cua`, defaulting `:composer_focused?` to `true` in CUA and `false` in Vim), `:composer_focused?`, and `:composer_text`. Tests and Storyboard can also override `:place`, `:recents`, `:recent_visits`, `:projects`, `:project_visits`, `:git`, `:provider_status`, `:model_label`, `:thinking_label`, `:installing_label`, `:review_count`, `:recent_chats`, `:file_meta`, and `:project_meta`.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    root = Keyword.get(opts, :project_root)
    place = Keyword.get_lazy(opts, :place, fn -> place_of(root) end)
    server = Keyword.get(opts, :project_server, Minga.Project)
    editing_model = Keyword.get(opts, :editing_model, :vim)

    visits =
      Keyword.get_lazy(opts, :recent_visits, fn ->
        if Keyword.has_key?(opts, :recents), do: [], else: recent_visits_of(place, server)
      end)

    recents = Keyword.get_lazy(opts, :recents, fn -> Enum.map(visits, &elem(&1, 0)) end)

    project_visits =
      Keyword.get_lazy(opts, :project_visits, fn ->
        if Keyword.has_key?(opts, :projects), do: [], else: projects_of(place, server)
      end)

    projects = Keyword.get_lazy(opts, :projects, fn -> Enum.map(project_visits, &elem(&1, 0)) end)
    projects = Enum.take(projects, @max_rows)

    overrides =
      opts
      |> Keyword.take([
        :provider_status,
        :model_label,
        :thinking_label,
        :installing_label,
        :review_count,
        :recent_chats,
        :file_meta,
        :project_meta
      ])
      |> Map.new()

    composer_focused? =
      Keyword.get_lazy(opts, :composer_focused?, fn -> editing_model == :cua end)

    canonical_root = if(root, do: canonical(root))
    canonical_projects = Map.new(projects, &{&1, canonical(&1)})
    bounded_recents = Enum.take(recents, @max_rows)
    canonical_recents = resolve_canonical_recents(bounded_recents, root, canonical_root)
    snapshot_ref = Keyword.get_lazy(opts, :snapshot_ref, &make_ref/0)
    events_registry = Keyword.get(opts, :events_registry, Minga.Events.default_registry())
    watch = {self(), snapshot_ref}

    {git, git_statuses, git_status_roots, root_git_root, resident_watched, request_dirs} =
      resolve_initial_git(
        opts,
        place,
        root,
        canonical_root,
        bounded_recents
      )

    {project_git, project_git_roots, project_watched, project_request_dirs} =
      resolve_initial_project_git(opts, projects, canonical_projects)

    home = %__MODULE__{
      place: place,
      root: root,
      canonical_root: canonical_root,
      root_git_root: root_git_root,
      launch_directory: Keyword.get_lazy(opts, :launch_directory, &launch_directory/0),
      git: git,
      git_statuses: git_statuses,
      git_status_roots: git_status_roots,
      recents: bounded_recents,
      canonical_recents: canonical_recents,
      recent_visits: visits |> Enum.take(@max_rows) |> Map.new(),
      project_visits: project_visits |> Enum.take(@max_rows) |> Map.new(),
      projects: projects,
      canonical_projects: canonical_projects,
      project_git: project_git,
      project_git_roots: project_git_roots,
      composer_focused?: composer_focused?,
      composer_text: Keyword.get(opts, :composer_text, "") |> clamp_composer_text(),
      snapshot_ref: snapshot_ref,
      overrides: overrides
    }

    unless Keyword.has_key?(opts, :git) do
      watched = MapSet.union(resident_watched, project_watched)
      all_requests = merge_request_items(request_dirs ++ project_request_dirs)
      announce_home_git_watches(watch, watched, project_git_roots, events_registry)

      Enum.each(all_requests, fn {dir, refresh?} ->
        request_git_status(dir, events_registry, watch, refresh?)
      end)
    end

    initial_chats = ordered_chat_ids(home, [])
    default_focus = if composer_focused?, do: nil, else: List.first(item_ids(home, initial_chats))
    %{home | focused_id: default_focus}
  end

  @doc """
  Ordered focusable item ids: primary left card rows (recent projects or recent files), then Recent chats/tasks, then actions, then All sessions.
  """
  @spec item_ids(t(), [String.t()]) :: [String.t()]
  def item_ids(%__MODULE__{} = home, task_ids) do
    action_ids =
      home
      |> actions()
      |> Enum.reverse()
      |> Enum.reduce([action_id(:agent_session_history)], fn action, acc ->
        [action_id(action) | acc]
      end)

    rows(home) ++ chat_item_ids(home, task_ids) ++ action_ids
  end

  @spec chat_item_ids(t(), [String.t()]) :: [String.t()]
  defp chat_item_ids(%__MODULE__{}, task_ids), do: Enum.take(task_ids, @max_recent_chats)

  @doc "The next actions for this home, as `{command, label}` in display order."
  @spec actions(t()) :: [{atom(), String.t()}]
  def actions(%__MODULE__{place: :project}) do
    [
      {:project_find_file, "Find a file"},
      {:toggle_file_tree, "File tree"},
      {:git_status, "Git status"},
      {:project_switch, "Switch project"}
    ]
  end

  def actions(%__MODULE__{place: :folder}) do
    [
      {:toggle_file_tree, "File tree"},
      {:project_find_file, "Find a file"},
      {:project_add, "Add as project"}
    ]
  end

  def actions(%__MODULE__{place: :outside}) do
    [
      {:project_new, "New project"},
      {:project_switch, "Switch project"},
      {:find_file, "Find a file"}
    ]
  end

  @doc "Focuses the prompt composer, clearing pending `gg` and active list focus."
  @spec focus_composer(t()) :: t()
  def focus_composer(%__MODULE__{} = home) do
    %{home | composer_focused?: true, pending_g?: false}
  end

  @doc "Blurs the prompt composer back to list navigation, restoring a default focused row if none is set or the previous focus is no longer visible."
  @spec blur_composer(t(), [String.t()]) :: t()
  def blur_composer(%__MODULE__{} = home, task_ids \\ []) do
    ids = item_ids(home, task_ids)

    focused =
      if is_binary(home.focused_id) and home.focused_id in ids do
        home.focused_id
      else
        List.first(ids)
      end

    %{home | composer_focused?: false, focused_id: focused, pending_g?: false}
  end

  @doc "Toggles focus between the prompt composer and the list."
  @spec toggle_composer_focus(t(), [String.t()]) :: t()
  def toggle_composer_focus(%__MODULE__{composer_focused?: true} = home, task_ids),
    do: blur_composer(home, task_ids)

  def toggle_composer_focus(%__MODULE__{composer_focused?: false} = home, _task_ids),
    do: focus_composer(home)

  @doc "Maximum UTF-8 byte length accepted by the Home prompt composer."
  @spec max_composer_bytes() :: pos_integer()
  def max_composer_bytes, do: @max_composer_bytes

  @doc "User-visible notice shown when composer input exceeds `max_composer_bytes/0`."
  @spec composer_limit_notice() :: String.t()
  def composer_limit_notice do
    "Home prompt is limited to #{@max_composer_bytes} bytes; keeping existing draft"
  end

  @doc "Replaces the prompt composer draft text when it fits within `max_composer_bytes/0`."
  @spec set_composer_text_checked(t(), String.t()) ::
          {:ok, t()} | {:error, :composer_limit_exceeded}
  def set_composer_text_checked(%__MODULE__{} = home, text) when is_binary(text) do
    if byte_size(text) <= @max_composer_bytes do
      {:ok, %{home | composer_text: text}}
    else
      {:error, :composer_limit_exceeded}
    end
  end

  @doc "Replaces the prompt composer draft text, keeping the existing draft if it would exceed `max_composer_bytes/0`."
  @spec set_composer_text(t(), String.t()) :: t()
  def set_composer_text(%__MODULE__{} = home, text) when is_binary(text) do
    case set_composer_text_checked(home, text) do
      {:ok, updated} -> updated
      {:error, :composer_limit_exceeded} -> home
    end
  end

  @doc "Appends text to the prompt composer draft when the combined text fits within `max_composer_bytes/0`."
  @spec append_composer_text_checked(t(), String.t()) ::
          {:ok, t()} | {:error, :composer_limit_exceeded}
  def append_composer_text_checked(%__MODULE__{composer_text: text} = home, addition)
      when is_binary(addition) do
    if byte_size(text) + byte_size(addition) <= @max_composer_bytes do
      {:ok, %{home | composer_text: text <> addition}}
    else
      {:error, :composer_limit_exceeded}
    end
  end

  @doc "Appends text to the prompt composer draft, keeping the existing draft if it would exceed `max_composer_bytes/0`."
  @spec append_composer_text(t(), String.t()) :: t()
  def append_composer_text(%__MODULE__{} = home, addition) when is_binary(addition) do
    case append_composer_text_checked(home, addition) do
      {:ok, updated} -> updated
      {:error, :composer_limit_exceeded} -> home
    end
  end

  @spec clamp_composer_text(String.t()) :: String.t()
  defp clamp_composer_text(text) when is_binary(text) and byte_size(text) <= @max_composer_bytes,
    do: text

  defp clamp_composer_text(text) when is_binary(text),
    do: Minga.Frontend.Protocol.Encoding.utf8_prefix_bytes(text, @max_composer_bytes)

  @doc "Deletes the last grapheme from the prompt composer draft."
  @spec delete_composer_grapheme(t()) :: t()
  def delete_composer_grapheme(%__MODULE__{composer_text: ""} = home), do: home

  def delete_composer_grapheme(%__MODULE__{composer_text: text} = home) do
    next =
      case String.graphemes(text) do
        [] -> ""
        graphemes -> graphemes |> Enum.drop(-1) |> Enum.join()
      end

    %{home | composer_text: next}
  end

  @doc "Clears the prompt composer draft text."
  @spec clear_composer(t()) :: t()
  def clear_composer(%__MODULE__{} = home), do: %{home | composer_text: ""}

  @doc "The item id for a next action."
  @spec action_id({atom(), String.t()} | atom()) :: String.t()
  def action_id({command, _label}), do: action_id(command)
  def action_id(command) when is_atom(command), do: "action-" <> Atom.to_string(command)

  @doc "The item id for the recent file at 1-based position `i`."
  @spec recent_id(pos_integer()) :: String.t()
  def recent_id(i) when is_integer(i) and i > 0, do: "recent-#{i}"

  @doc "The item id for the recent project at 1-based position `i`."
  @spec project_id(pos_integer()) :: String.t()
  def project_id(i) when is_integer(i) and i > 0, do: "project-#{i}"

  @doc "The item id for a Minga task or recent chat, by its exact conversation id."
  @spec task_id(String.t()) :: String.t()
  def task_id(id) when is_binary(id), do: "task-" <> id

  @type activation ::
          {:edit, String.t()}
          | {:open_project, String.t()}
          | {:conversation, String.t()}
          | {:command, atom()}

  @type ordered_chat :: {:override, chat_override()} | {:task, task()}

  @doc "Derives the Home composer's default provider status from installing count, provider module, and open conversations."
  @spec provider_status(non_neg_integer(), module() | nil, non_neg_integer()) ::
          :none | :connected | :installing
  def provider_status(installing_count, _provider_module, _conversation_count)
      when installing_count > 0,
      do: :installing

  def provider_status(_installing_count, nil, conversation_count) when conversation_count > 0,
    do: :connected

  def provider_status(_installing_count, nil, _conversation_count), do: :none

  def provider_status(_installing_count, _provider_module, _conversation_count), do: :connected

  @doc "Maps a live state atom to its `recent_chats` subgroup (`:active` for needs-you/working, `:earlier` otherwise)."
  @spec chat_group(atom() | nil) :: :active | :earlier
  def chat_group(state) when state in [:needs_you, :working], do: :active
  def chat_group(_state), do: :earlier

  @doc """
  Orders Home's recent chats with `:active` rows ahead of `:earlier` rows, preserving order within each group.

  Shared by `item_ids/2`, `numbered_activation/3`, and `EmptyStateBuilder` so jump keys, list focus order, and number activation always agree.
  """
  @spec order_chats(t(), [task()]) :: [ordered_chat()]
  def order_chats(%__MODULE__{overrides: %{recent_chats: chats}}, _tasks)
      when is_list(chats) do
    {active, earlier} =
      Enum.split_with(chats, fn chat ->
        live_state = Map.get(chat, :live_state, :none)
        Map.get(chat, :group, chat_group(live_state)) == :active
      end)

    (active ++ earlier)
    |> Enum.take(@max_recent_chats)
    |> Enum.map(&{:override, &1})
  end

  def order_chats(%__MODULE__{}, tasks) do
    {active, earlier} =
      Enum.split_with(tasks, fn {_id, entry, _root} ->
        chat_group(MingaEditor.Agent.Tasks.Entry.state(entry)) == :active
      end)

    (active ++ earlier)
    |> Enum.take(@max_recent_chats)
    |> Enum.map(&{:task, &1})
  end

  @doc "The ordered item ids of the Home's recent chats (active before earlier)."
  @spec ordered_chat_ids(t(), [task()]) :: [String.t()]
  def ordered_chat_ids(%__MODULE__{} = home, tasks) do
    Enum.map(order_chats(home, tasks), fn
      {:override, chat} -> task_id(chat.id)
      {:task, {id, _entry, _root}} -> task_id(id)
    end)
  end

  @doc "Resolves the number key's recent file, recent project, or chat row on this home."
  @spec numbered_activation(t(), pos_integer()) :: activation() | nil
  @spec numbered_activation(t(), pos_integer(), [task()]) :: activation() | nil
  def numbered_activation(home, number, tasks \\ [])

  def numbered_activation(%__MODULE__{place: :outside, projects: projects} = home, number, tasks) do
    if number <= length(projects) do
      row_activation(home, :project, number)
    else
      chat_activation_at(home, tasks, number - length(projects))
    end
  end

  def numbered_activation(%__MODULE__{recents: recents} = home, number, tasks) do
    if number <= length(recents) do
      row_activation(home, :recent, number)
    else
      chat_activation_at(home, tasks, number - length(recents))
    end
  end

  @doc "Resolves the number key's recent file, recent project, or chat row on this home from the rendered chat item IDs."
  @spec numbered_activation_for_chat_ids(t(), pos_integer(), [String.t()]) :: activation() | nil
  def numbered_activation_for_chat_ids(
        %__MODULE__{place: :outside, projects: projects} = home,
        number,
        chat_ids
      )
      when is_list(chat_ids) do
    if number <= length(projects) do
      row_activation(home, :project, number)
    else
      chat_activation_by_id(home, chat_ids, number - length(projects))
    end
  end

  def numbered_activation_for_chat_ids(
        %__MODULE__{recents: recents} = home,
        number,
        chat_ids
      )
      when is_list(chat_ids) do
    if number <= length(recents) do
      row_activation(home, :recent, number)
    else
      chat_activation_by_id(home, chat_ids, number - length(recents))
    end
  end

  @spec chat_activation_by_id(t(), [String.t()], pos_integer()) :: activation() | nil
  defp chat_activation_by_id(%__MODULE__{} = home, chat_ids, index) when index > 0 do
    case Enum.at(chat_ids, index - 1) do
      id when is_binary(id) -> activation(home, id)
      nil -> nil
    end
  end

  defp chat_activation_by_id(%__MODULE__{}, _chat_ids, _index), do: nil

  @spec chat_activation_at(t(), [task()], pos_integer()) :: activation() | nil
  defp chat_activation_at(%__MODULE__{} = home, tasks, index) when index > 0 do
    case Enum.at(order_chats(home, tasks), index - 1) do
      {:override, %{id: id}} when is_binary(id) -> {:conversation, id}
      {:task, {id, _entry, _root}} when is_binary(id) -> {:conversation, id}
      _other -> nil
    end
  end

  defp chat_activation_at(%__MODULE__{}, _tasks, _index), do: nil

  @doc "Resolves a home item ID in the current snapshot without performing its action."
  @spec activation(t(), String.t()) :: activation() | nil
  def activation(%__MODULE__{} = home, "recent-" <> idx),
    do: resolve_row(home, :recent, idx)

  def activation(%__MODULE__{} = home, "project-" <> idx),
    do: resolve_row(home, :project, idx)

  def activation(%__MODULE__{}, "task-" <> id) when byte_size(id) > 0,
    do: {:conversation, id}

  def activation(%__MODULE__{}, "chat-" <> id) when byte_size(id) > 0,
    do: {:conversation, id}

  def activation(%__MODULE__{} = home, "action-" <> name = id) do
    from_actions =
      Enum.find_value(actions(home), fn {command, _label} ->
        if action_id(command) == id, do: {:command, command}
      end)

    from_actions || known_action(name)
  end

  def activation(%__MODULE__{}, _id), do: nil

  @spec known_action(String.t()) :: {:command, atom()} | nil
  defp known_action(name) do
    case Enum.find(@known_home_actions, &(Atom.to_string(&1) == name)) do
      nil -> nil
      command -> {:command, command}
    end
  end

  @spec resolve_row(t(), :recent | :project, String.t()) :: activation() | nil
  defp resolve_row(home, kind, idx) do
    case Integer.parse(idx) do
      {i, ""} when i > 0 -> row_activation(home, kind, i)
      _other -> nil
    end
  end

  @spec row_activation(t(), :recent | :project, pos_integer()) :: activation() | nil
  defp row_activation(%__MODULE__{recents: recents, root: root}, :recent, i) do
    case Enum.at(recents, i - 1) do
      path when is_binary(path) -> {:edit, if(root, do: Path.expand(path, root), else: path)}
      _other -> nil
    end
  end

  defp row_activation(%__MODULE__{projects: projects}, :project, i) do
    case Enum.at(projects, i - 1) do
      nil -> nil
      root -> {:open_project, root}
    end
  end

  @doc """
  Marks the recent projects with unsaved text waiting in swap files (`Minga.Session.recoverable_projects/1`), so the home says where text can be recovered.

  Roots are compared as canonical paths, the way session files are keyed.
  """
  @spec mark_waiting(t(), [%{root: String.t() | nil, files: pos_integer()}]) :: t()
  def mark_waiting(%__MODULE__{projects: projects} = home, waiting) do
    roots =
      for %{root: root} when is_binary(root) <- waiting, into: MapSet.new(), do: canonical(root)

    %{
      home
      | waiting: projects |> Enum.filter(&MapSet.member?(roots, canonical(&1))) |> MapSet.new()
    }
  end

  @doc "True when a recent project has unsaved text waiting."
  @spec waiting?(t(), String.t()) :: boolean()
  def waiting?(%__MODULE__{waiting: waiting}, root), do: MapSet.member?(waiting, root)

  @spec canonical(String.t()) :: String.t()
  defp canonical(root) do
    case Minga.Project.Root.canonical_path(root) do
      {:ok, path} -> path
      _error -> Path.expand(root)
    end
  end

  @doc """
  Takes a repository's new status for the header and matching recent project rows, when a tracked path is inside that repository.

  `Git.Repo` publishes status on `:git_status_changed`; the home starts without it when the repository was not tracked yet.
  """
  @spec accept_git(t(), Minga.Events.GitStatusEvent.t()) :: t()
  def accept_git(%__MODULE__{} = home, %Minga.Events.GitStatusEvent{} = event)
      when is_binary(event.branch) do
    scope_root = Map.get(event, :entry_base_path) || event.git_root
    scope_canonical = canonical(scope_root)
    git_canonical = canonical(event.git_root)

    {git, root_git_root} =
      case header_git_update(home, event, scope_root, scope_canonical, git_canonical) do
        {:ok, updated_git} -> {updated_git, event.git_root}
        {:incomplete, updated_git} -> {updated_git, event.git_root}
        :ignore -> {home.git, home.root_git_root}
      end

    {git_statuses, git_status_roots} =
      update_git_statuses(home, event, scope_root, scope_canonical, git_canonical)

    {project_git, project_git_roots} =
      Enum.reduce(home.projects, {home.project_git, home.project_git_roots}, fn proj_root,
                                                                                {git_acc,
                                                                                 roots_acc} ->
        proj_canonical = Map.get(home.canonical_projects, proj_root)
        known_git_root = Map.get(roots_acc, proj_root)

        if owns_git_target?(
             proj_root,
             proj_canonical,
             known_git_root,
             event.git_root,
             git_canonical
           ) do
          apply_project_git_update(
            {git_acc, roots_acc},
            proj_root,
            proj_canonical,
            event,
            scope_root,
            scope_canonical
          )
        else
          {git_acc, roots_acc}
        end
      end)

    %{
      home
      | git: git,
        git_statuses: git_statuses,
        git_status_roots: git_status_roots,
        root_git_root: root_git_root,
        project_git: project_git,
        project_git_roots: project_git_roots
    }
  end

  def accept_git(%__MODULE__{} = home, _event), do: home

  @spec apply_project_git_update(
          {%{String.t() => git()}, %{String.t() => String.t()}},
          String.t(),
          String.t() | nil,
          Minga.Events.GitStatusEvent.t(),
          String.t(),
          String.t()
        ) :: {%{String.t() => git()}, %{String.t() => String.t()}}
  defp apply_project_git_update(
         {git_acc, roots_acc},
         proj_root,
         proj_canonical,
         event,
         scope_root,
         scope_canonical
       ) do
    case project_git_facts(proj_root, proj_canonical, event, scope_root, scope_canonical) do
      {:ok, facts} ->
        {Map.put(git_acc, proj_root, facts), Map.put(roots_acc, proj_root, event.git_root)}

      {:incomplete, facts} ->
        {Map.put(git_acc, proj_root, facts), Map.put(roots_acc, proj_root, event.git_root)}

      :ignore ->
        {git_acc, roots_acc}
    end
  end

  @spec header_git_update(t(), map(), String.t(), String.t(), String.t()) ::
          {:ok, git()} | {:incomplete, git()} | :ignore
  defp header_git_update(
         %__MODULE__{
           place: :project,
           root: root,
           canonical_root: canonical_root,
           root_git_root: known_git_root
         },
         event,
         scope_root,
         scope_canonical,
         git_canonical
       )
       when is_binary(root) do
    if owns_git_target?(root, canonical_root, known_git_root, event.git_root, git_canonical) do
      project_git_facts(root, canonical_root, event, scope_root, scope_canonical)
    else
      :ignore
    end
  end

  defp header_git_update(_home, _event, _scope_root, _scope_canonical, _git_canonical),
    do: :ignore

  @type task :: {String.t(), MingaEditor.Agent.Tasks.Entry.t(), String.t() | nil}

  @doc "Lists the project's tracked tasks whose exact conversation can open from Home."
  @spec tasks(MingaEditor.Agent.Tasks.t(), MingaEditor.State.Conversations.t(), t()) :: [task()]
  def tasks(%MingaEditor.Agent.Tasks{} = tasks, conversations, %__MODULE__{} = home) do
    for %{item: %MingaEditor.Agent.Tasks.Entry{pid: pid, task_id: id} = entry, depth: 0} <-
          MingaEditor.Agent.Tasks.tree(tasks),
        %Conversation{session: ^pid} = conversation <- [Map.get(conversations, id)],
        in_project?(conversation, home),
        do: {id, entry, conversation.project_root}
  end

  @spec in_project?(Conversation.t(), t()) :: boolean()
  defp in_project?(%Conversation{project_root: nil}, _home), do: true
  defp in_project?(_conversation, %__MODULE__{root: nil}), do: true

  # Local conversations capture their canonical source root at launch or restore.
  defp in_project?(%Conversation{remote_session: nil, project_root: task_root}, home),
    do: task_root == home.canonical_root

  # A remote conversation is associated with the original local tree spelling.
  defp in_project?(%Conversation{project_root: task_root}, home),
    do: Path.expand(task_root) == Path.expand(home.root)

  @doc "The item ids of the tasks the home lists, for the focus functions."
  @spec task_ids(MingaEditor.Agent.Tasks.t(), MingaEditor.State.Conversations.t(), t()) :: [
          String.t()
        ]
  def task_ids(tasks, conversations, home),
    do: tasks |> tasks(conversations, home) |> Enum.map(fn {id, _entry, _root} -> task_id(id) end)

  @doc "Moves focus by one step or to an edge, over the primary rows, recent chats, actions, and All sessions."
  @spec move_focus(t(), :next | :prev | :first | :last, [String.t()]) :: t()
  def move_focus(%__MODULE__{} = home, direction, task_ids) do
    ids = item_ids(home, task_ids)
    current = Enum.find_index(ids, &(&1 == home.focused_id)) || 0

    target =
      case direction do
        :next -> min(current + 1, length(ids) - 1)
        :prev -> max(current - 1, 0)
        :first -> 0
        :last -> length(ids) - 1
      end

    %{home | focused_id: Enum.at(ids, target), composer_focused?: false}
  end

  @doc "Sets focus to a specific item id when it exists."
  @spec focus(t(), String.t(), [String.t()]) :: t()
  def focus(%__MODULE__{} = home, id, task_ids) do
    if id in item_ids(home, task_ids),
      do: %{home | focused_id: id, composer_focused?: false},
      else: home
  end

  @doc """
  Handles a `g` keypress for the `gg` go-to-first chord.

  The first `g` arms the pending state; the second moves focus to the first item. Any other key must call `clear_pending_g/1`.
  """
  @spec press_g(t(), [String.t()]) :: t()
  def press_g(%__MODULE__{pending_g?: true} = home, task_ids) do
    %{move_focus(home, :first, task_ids) | pending_g?: false}
  end

  def press_g(%__MODULE__{} = home, _task_ids), do: %{home | pending_g?: true}

  @doc "Disarms a pending `gg` chord."
  @spec clear_pending_g(t()) :: t()
  def clear_pending_g(%__MODULE__{} = home), do: %{home | pending_g?: false}

  @spec rows(t()) :: [String.t()]
  defp rows(%__MODULE__{place: :outside, projects: projects}),
    do: projects |> Enum.with_index(1) |> Enum.map(fn {_root, i} -> project_id(i) end)

  defp rows(%__MODULE__{recents: recents}),
    do: recents |> Enum.with_index(1) |> Enum.map(fn {_path, i} -> recent_id(i) end)

  # A root with a project marker (`.git`, `mix.exs` and the others) is a project.
  # Any other directory is a folder Minga uses as the root for now.
  @spec place_of(String.t() | nil) :: place()
  defp place_of(nil), do: :outside

  defp place_of(root) do
    case Detector.detect_at_directory(root) do
      {:ok, ^root, _type} -> :project
      _other -> :folder
    end
  end

  @doc "Releases repository watches held for a departing Home snapshot."
  @spec maybe_release_git_watches(t() | nil, t() | nil, Minga.Events.registry()) :: :ok
  def maybe_release_git_watches(%__MODULE__{snapshot_ref: ref}, nil, registry)
      when is_reference(ref) do
    Minga.Events.broadcast(
      :home_git_watched,
      %Minga.Events.HomeGitWatchedEvent{owner: self(), ref: ref, mode: :release, repos: []},
      registry
    )

    :ok
  end

  def maybe_release_git_watches(_old_home, _new_home, _registry), do: :ok

  @typep watch_context :: {pid(), reference()}

  @typep request_item :: String.t() | {:refresh, String.t()}

  @spec resolve_initial_git(
          keyword(),
          place(),
          String.t() | nil,
          String.t() | nil,
          [String.t()]
        ) ::
          {git() | nil, %{String.t() => String.t()}, %{String.t() => String.t()},
           String.t() | nil, MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp resolve_initial_git(opts, place, root, canonical_root, recents) do
    if Keyword.has_key?(opts, :git) do
      git = Keyword.get(opts, :git)

      known_root =
        Keyword.get(opts, :root_git_root) || if(is_map(git), do: Map.get(git, :git_root))

      statuses = explicit_git_statuses(opts, git, root)

      status_roots =
        if is_binary(known_root), do: Map.new(Map.keys(statuses), &{&1, known_root}), else: %{}

      {git, statuses, status_roots, known_root, MapSet.new(), []}
    else
      git_of(place, root, canonical_root, recents)
    end
  end

  @spec resolve_initial_project_git(keyword(), [String.t()], %{String.t() => String.t()}) ::
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp resolve_initial_project_git(opts, projects, canonical_projects) do
    if Keyword.has_key?(opts, :project_git) do
      {Keyword.get(opts, :project_git, %{}), Keyword.get(opts, :project_git_roots, %{}),
       MapSet.new(), []}
    else
      project_git_of(projects, canonical_projects)
    end
  end

  @spec explicit_git_statuses(keyword(), git() | map() | nil, String.t() | nil) ::
          %{String.t() => String.t()}
  defp explicit_git_statuses(opts, git, root) do
    case {Keyword.fetch(opts, :git_statuses), git} do
      {{:ok, map}, _} when is_map(map) ->
        map

      {:error, %{entries: entries} = map} ->
        base = Map.get(map, :entry_base_path) || Map.get(map, :git_root) || root
        if is_binary(base), do: git_statuses_from_entries(entries, base), else: %{}

      _other ->
        %{}
    end
  end

  @spec git_of(place(), String.t() | nil, String.t() | nil, [String.t()]) ::
          {git() | nil, %{String.t() => String.t()}, %{String.t() => String.t()},
           String.t() | nil, MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp git_of(:project, root, canonical_root, recents) when is_binary(root) do
    {git, root_git_root, requested, header_watched, header_requests} =
      case resident_git_status(root) do
        {:ok, %{branch: branch} = snapshot} when is_binary(branch) ->
          {header_git, git_root, header_requests} =
            seed_header_git(root, canonical_root, snapshot)

          watched =
            if is_binary(git_root),
              do: MapSet.new([{git_root, root}]),
              else: MapSet.new()

          {header_git, git_root, MapSet.new(), watched, header_requests}

        {:ok, snapshot} ->
          header_requests = branchless_header_requests(root, canonical_root, snapshot)

          watched =
            if is_binary(snapshot.git_root),
              do: MapSet.new([{snapshot.git_root, root}]),
              else: MapSet.new()

          {nil, nil, MapSet.new(), watched, header_requests}

        status when status in [:not_tracked, :pending] ->
          {nil, nil, MapSet.new([root]), MapSet.new(), [root]}
      end

    {statuses, status_roots, recent_watched, recent_requests} =
      seed_recent_git_statuses(recents, root, canonical_root, requested)

    {git, statuses, status_roots, root_git_root, MapSet.union(header_watched, recent_watched),
     header_requests ++ recent_requests}
  end

  defp git_of(:folder, root, canonical_root, recents) when is_binary(root) do
    {statuses, status_roots, recent_watched, recent_requests} =
      seed_recent_git_statuses(recents, root, canonical_root, MapSet.new())

    {nil, statuses, status_roots, nil, recent_watched, recent_requests}
  end

  defp git_of(_place, _root, _canonical_root, _recents),
    do: {nil, %{}, %{}, nil, MapSet.new(), []}

  @spec branchless_header_requests(String.t(), String.t() | nil, map()) :: [request_item()]
  defp branchless_header_requests(root, canonical_root, snapshot) do
    scope_root = Map.get(snapshot, :entry_base_path) || snapshot.git_root || root
    scope_canonical = canonical(scope_root)

    if path_in_git_root?(root, canonical_root, scope_root, scope_canonical) do
      if is_binary(snapshot.git_root), do: [{:refresh, root}], else: []
    else
      [root]
    end
  end

  @spec seed_header_git(String.t(), String.t() | nil, map()) ::
          {git() | nil, String.t() | nil, [request_item()]}
  defp seed_header_git(root, canonical_root, snapshot) do
    scope_root = Map.get(snapshot, :entry_base_path) || snapshot.git_root || root
    scope_canonical = canonical(scope_root)
    git_canonical = canonical(snapshot.git_root)

    if owns_git_target?(root, canonical_root, nil, snapshot.git_root, git_canonical) do
      case project_git_facts(root, canonical_root, snapshot, scope_root, scope_canonical) do
        {:ok, git} -> {git, snapshot.git_root, []}
        {:incomplete, git} -> {git, snapshot.git_root, [{:refresh, root}]}
        :ignore -> {nil, nil, [root]}
      end
    else
      {nil, nil, [root]}
    end
  end

  @spec seed_recent_git_statuses(
          [String.t()],
          String.t(),
          String.t() | nil,
          MapSet.t(String.t())
        ) ::
          {%{String.t() => String.t()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [String.t()]}
  defp seed_recent_git_statuses([], _root, _canonical_root, _requested),
    do: {%{}, %{}, MapSet.new(), []}

  defp seed_recent_git_statuses(recents, root, canonical_root, requested) do
    candidate_lists = Enum.map(recents, &recent_candidates(&1, root, canonical_root))

    all_targets =
      candidate_lists
      |> List.flatten()
      |> MapSet.new()

    state = %{
      statuses: %{},
      status_roots: %{},
      all_targets: all_targets,
      repo_cache: %{},
      requested: requested,
      request_dirs: [],
      watched: MapSet.new()
    }

    final =
      Enum.reduce(candidate_lists, state, fn candidates, acc ->
        seed_one_recent_git(candidates, root, canonical_root, nil, acc)
      end)

    {final.statuses, final.status_roots, final.watched, Enum.reverse(final.request_dirs)}
  end

  @spec seed_one_recent_git(
          [String.t()],
          String.t(),
          String.t() | nil,
          Minga.Events.registry(),
          map()
        ) :: map()
  defp seed_one_recent_git([], _root, _canonical_root, _registry, acc), do: acc

  defp seed_one_recent_git([primary | _] = candidates, root, canonical_root, registry, acc) do
    case find_resident_candidate_status(candidates) do
      {:ok, cand, %{git_root: file_git_root} = snapshot} ->
        apply_recent_snapshot(
          candidates,
          cand,
          snapshot,
          file_git_root,
          root,
          canonical_root,
          registry,
          acc
        )

      {:pending, cand} ->
        stop_root = tracked_git_root(cand, canonical(cand)) || root

        request_recent_git_dir(
          Path.dirname(cand),
          root,
          canonical_root,
          stop_root,
          stop_root,
          registry,
          acc
        )

      :not_tracked ->
        request_recent_git_dir(
          Path.dirname(primary),
          root,
          canonical_root,
          root,
          root,
          registry,
          acc
        )
    end
  end

  @spec request_recent_git_dir(
          String.t(),
          String.t(),
          String.t() | nil,
          String.t(),
          String.t(),
          Minga.Events.registry(),
          map()
        ) :: map()
  defp request_recent_git_dir(dir, root, canonical_root, stop_root, fallback_key, registry, acc) do
    stop_canonical = canonical(stop_root)

    case nearest_dot_git_dir(Path.expand(dir), Path.expand(stop_root)) ||
           nearest_dot_git_dir(canonical(dir), stop_canonical) do
      nil ->
        target = scoped_request_dir(dir, root, canonical_root)
        key = if target == root, do: fallback_key, else: target
        request_git_status_once(target, key, registry, acc)

      found ->
        request_git_status_once(found, found, registry, acc)
    end
  end

  @spec scoped_request_dir(String.t(), String.t(), String.t() | nil) :: String.t()
  defp scoped_request_dir(dir, root, canonical_root) do
    root_canonical = canonical_root || canonical(root)
    if path_in_git_root?(dir, canonical(dir), root, root_canonical), do: root, else: dir
  end

  @spec find_resident_candidate_status([String.t()]) ::
          {:ok, String.t(), Minga.Git.Repo.status_snapshot()}
          | {:pending, String.t()}
          | :not_tracked
  defp find_resident_candidate_status(candidates) do
    Enum.reduce_while(candidates, :not_tracked, fn cand, acc ->
      case resident_git_status(cand) do
        {:ok, snapshot} -> {:halt, {:ok, cand, snapshot}}
        :pending -> {:cont, first_pending(acc, cand)}
        :not_tracked -> {:cont, acc}
      end
    end)
  end

  @spec first_pending(:not_tracked | {:pending, String.t()}, String.t()) :: {:pending, String.t()}
  defp first_pending({:pending, _existing} = pending, _cand), do: pending
  defp first_pending(_acc, cand), do: {:pending, cand}

  @spec apply_recent_snapshot(
          [String.t()],
          String.t(),
          map(),
          String.t(),
          String.t(),
          String.t() | nil,
          Minga.Events.registry(),
          map()
        ) :: map()
  defp apply_recent_snapshot(
         candidates,
         primary,
         snapshot,
         file_git_root,
         root,
         canonical_root,
         registry,
         acc
       ) do
    primary_canonical = canonical(primary)
    git_canonical = canonical(file_git_root)

    if owns_git_target?(primary, primary_canonical, nil, file_git_root, git_canonical) do
      merge_recent_snapshot_statuses(
        candidates,
        primary,
        snapshot,
        file_git_root,
        root,
        canonical_root,
        registry,
        acc
      )
    else
      maybe_request_nested_git(
        Path.dirname(primary),
        file_git_root,
        git_canonical,
        registry,
        acc
      )
    end
  end

  @spec merge_recent_snapshot_statuses(
          [String.t()],
          String.t(),
          map(),
          String.t(),
          String.t(),
          String.t() | nil,
          Minga.Events.registry(),
          map()
        ) :: map()
  defp merge_recent_snapshot_statuses(
         candidates,
         primary,
         snapshot,
         file_git_root,
         root,
         canonical_root,
         registry,
         acc
       ) do
    scope_root = Map.get(snapshot, :entry_base_path) || file_git_root
    scope_canonical = canonical(scope_root)

    case Enum.filter(
           candidates,
           &path_in_git_root?(&1, canonical(&1), scope_root, scope_canonical)
         ) do
      [] ->
        target = scoped_request_dir(Path.dirname(primary), root, canonical_root)
        request_git_status_once(target, file_git_root, registry, acc)

      in_scope ->
        watch_scope = recent_watch_scope(file_git_root, root, canonical_root)
        acc = Map.update!(acc, :watched, &MapSet.put(&1, {file_git_root, watch_scope}))

        merge_complete_in_scope(
          in_scope,
          snapshot,
          file_git_root,
          scope_root,
          watch_scope || file_git_root,
          registry,
          acc
        )
    end
  end

  @spec recent_watch_scope(String.t(), String.t(), String.t() | nil) :: String.t() | nil
  defp recent_watch_scope(file_git_root, root, canonical_root) do
    if path_in_git_root?(root, canonical_root, file_git_root, canonical(file_git_root)),
      do: root,
      else: nil
  end

  @spec merge_complete_in_scope(
          [String.t()],
          map(),
          String.t(),
          String.t(),
          String.t(),
          Minga.Events.registry(),
          map()
        ) :: map()
  defp merge_complete_in_scope(
         _in_scope,
         %{entries_complete?: false},
         file_git_root,
         _scope_root,
         refresh_target,
         registry,
         acc
       ) do
    request_git_status_once({:refresh, refresh_target}, file_git_root, registry, acc)
  end

  defp merge_complete_in_scope(
         in_scope,
         snapshot,
         file_git_root,
         scope_root,
         _refresh_target,
         _registry,
         acc
       ) do
    {entry_statuses, acc} =
      cached_event_statuses(acc, file_git_root, snapshot.entries, scope_root)

    Enum.reduce(
      in_scope,
      acc,
      &put_recent_candidate_status(&2, &1, entry_statuses, file_git_root)
    )
  end

  @spec request_git_status_once(request_item(), String.t(), term(), map()) :: map()
  defp request_git_status_once(item, key, _registry, acc) do
    if MapSet.member?(acc.requested, key) do
      acc
    else
      %{
        acc
        | requested: MapSet.put(acc.requested, key),
          request_dirs: [item | acc.request_dirs]
      }
    end
  end

  @spec cached_event_statuses(map(), String.t(), term(), String.t()) ::
          {%{String.t() => String.t()}, map()}
  defp cached_event_statuses(acc, git_root, entries, scope_root) do
    case Map.fetch(acc.repo_cache, git_root) do
      {:ok, cached} ->
        {cached, acc}

      :error ->
        computed = git_statuses_from_entries(entries, scope_root, acc.all_targets)
        {computed, %{acc | repo_cache: Map.put(acc.repo_cache, git_root, computed)}}
    end
  end

  @spec put_recent_candidate_status(map(), String.t(), %{String.t() => String.t()}, String.t()) ::
          map()
  defp put_recent_candidate_status(acc, cand, entry_statuses, git_root) do
    case Map.fetch(entry_statuses, cand) do
      {:ok, code} ->
        %{
          acc
          | statuses: Map.put(acc.statuses, cand, code),
            status_roots: Map.put(acc.status_roots, cand, git_root)
        }

      :error ->
        acc
    end
  end

  @spec maybe_request_nested_git(
          String.t(),
          String.t(),
          String.t(),
          Minga.Events.registry(),
          map()
        ) :: map()
  defp maybe_request_nested_git(dir, stop_root, stop_canonical, registry, acc) do
    nested_root =
      nearest_dot_git_dir(Path.expand(dir), Path.expand(stop_root)) ||
        nearest_dot_git_dir(canonical(dir), stop_canonical)

    case nested_root do
      nil -> acc
      found -> request_git_status_once(found, found, registry, acc)
    end
  end

  @spec update_git_statuses(
          t(),
          Minga.Events.GitStatusEvent.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: {%{String.t() => String.t()}, %{String.t() => String.t()}}
  defp update_git_statuses(
         home,
         %{entries_complete?: false} = event,
         scope_root,
         scope_canonical,
         git_canonical
       ) do
    drop_owned_git_statuses(
      home.git_statuses,
      home.git_status_roots,
      event.git_root,
      git_canonical,
      scope_root,
      scope_canonical
    )
  end

  defp update_git_statuses(home, event, scope_root, scope_canonical, git_canonical) do
    {statuses, status_roots} =
      drop_owned_git_statuses(
        home.git_statuses,
        home.git_status_roots,
        event.git_root,
        git_canonical,
        scope_root,
        scope_canonical
      )

    owned_targets =
      owned_recent_candidates(
        home,
        status_roots,
        event.git_root,
        git_canonical,
        scope_root,
        scope_canonical
      )

    matched = git_statuses_from_entries(event.entries, scope_root, owned_targets)

    Enum.reduce(matched, {statuses, status_roots}, fn {path, code}, {s_acc, r_acc} ->
      {Map.put(s_acc, path, code), Map.put(r_acc, path, event.git_root)}
    end)
  end

  @spec drop_owned_git_statuses(
          %{String.t() => String.t()},
          %{String.t() => String.t()},
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: {%{String.t() => String.t()}, %{String.t() => String.t()}}
  defp drop_owned_git_statuses(
         statuses,
         status_roots,
         git_root,
         git_canonical,
         scope_root,
         scope_canonical
       ) do
    Enum.reduce(statuses, {%{}, %{}}, fn {path, code}, {s_acc, r_acc} ->
      owner = Map.get(status_roots, path)

      stale? =
        is_binary(owner) and
          same_root?(owner, canonical(owner), git_root, git_canonical) and
          path_in_git_root?(path, canonical(path), scope_root, scope_canonical)

      if stale? do
        {s_acc, r_acc}
      else
        {Map.put(s_acc, path, code), if(owner, do: Map.put(r_acc, path, owner), else: r_acc)}
      end
    end)
  end

  @spec owned_recent_candidates(
          t(),
          %{String.t() => String.t()},
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: MapSet.t(String.t())
  defp owned_recent_candidates(%__MODULE__{root: nil}, _sr, _gr, _gc, _sc_r, _sc_c),
    do: MapSet.new()

  defp owned_recent_candidates(%__MODULE__{recents: []}, _sr, _gr, _gc, _sc_r, _sc_c),
    do: MapSet.new()

  defp owned_recent_candidates(
         %__MODULE__{root: root, canonical_root: canonical_root, recents: recents},
         status_roots,
         git_root,
         git_canonical,
         scope_root,
         scope_canonical
       ) do
    recents
    |> Enum.flat_map(&recent_candidates(&1, root, canonical_root))
    |> Enum.reduce(MapSet.new(), fn cand, acc ->
      cand_canonical = canonical(cand)
      owner = Map.get(status_roots, cand)

      if owns_git_target?(cand, cand_canonical, owner, git_root, git_canonical) and
           path_in_git_root?(cand, cand_canonical, scope_root, scope_canonical) do
        MapSet.put(acc, cand)
      else
        acc
      end
    end)
  end

  @doc "Returns candidate paths for a Home recent file row without filesystem calls, including any resolved canonical target."
  @spec recent_candidate_paths(t(), String.t()) :: [String.t()]
  def recent_candidate_paths(%__MODULE__{} = home, path) when is_binary(path) do
    base = expanded_candidate_paths(path, home.root, home.canonical_root)

    case Map.get(home.canonical_recents, path) do
      canonical_path when is_binary(canonical_path) ->
        if canonical_path in base,
          do: base,
          else: Enum.reverse([canonical_path | Enum.reverse(base)])

      nil ->
        base
    end
  end

  @doc "Returns expanded and root-swapped candidate paths for a recent path without filesystem calls."
  @spec expanded_candidate_paths(String.t(), String.t() | nil, String.t() | nil) :: [String.t()]
  def expanded_candidate_paths(path, root, canonical_root) when is_binary(path) do
    candidates =
      case Path.type(path) do
        :absolute ->
          expanded = Path.expand(path)

          swapped =
            swap_root_prefix(expanded, root, canonical_root) ++
              swap_root_prefix(expanded, canonical_root, root)

          [expanded | swapped] ++ [path]

        _relative ->
          [
            if(is_binary(root), do: Path.expand(path, root)),
            if(is_binary(canonical_root) and canonical_root != root,
              do: Path.expand(path, canonical_root)
            ),
            path
          ]
      end

    candidates |> Enum.filter(&is_binary/1) |> Enum.uniq()
  end

  @spec resolve_canonical_recents([String.t()], String.t() | nil, String.t() | nil) ::
          %{String.t() => String.t()}
  defp resolve_canonical_recents([], _root, _canonical_root), do: %{}

  defp resolve_canonical_recents(recents, root, canonical_root) do
    Enum.reduce(recents, %{}, fn recent, acc ->
      case resolve_canonical_recent(recent, root, canonical_root) do
        nil -> acc
        resolved -> Map.put(acc, recent, resolved)
      end
    end)
  end

  @spec resolve_canonical_recent(String.t(), String.t() | nil, String.t() | nil) ::
          String.t() | nil
  defp resolve_canonical_recent(recent, root, canonical_root) do
    target =
      case Path.type(recent) do
        :absolute -> Path.expand(recent)
        _relative when is_binary(root) -> Path.expand(recent, root)
        _relative when is_binary(canonical_root) -> Path.expand(recent, canonical_root)
        _relative -> nil
      end

    if is_binary(target), do: canonical(target)
  end

  @spec recent_candidates(String.t(), String.t(), String.t() | nil) :: [String.t()]
  defp recent_candidates(recent, root, canonical_root) do
    recent
    |> expanded_candidate_paths(root, canonical_root)
    |> Enum.reject(&(&1 == recent and Path.type(recent) != :absolute))
    |> Enum.flat_map(&[&1, canonical(&1)])
    |> Enum.uniq()
  end

  @spec swap_root_prefix(String.t(), String.t() | nil, String.t() | nil) :: [String.t()]
  defp swap_root_prefix(path, from_root, to_root)
       when is_binary(from_root) and is_binary(to_root) and from_root != to_root do
    expanded_from = Path.expand(from_root)
    prefix = if expanded_from == "/", do: "/", else: expanded_from <> "/"

    if String.starts_with?(path, prefix) do
      [Path.expand(String.replace_prefix(path, prefix, ""), to_root)]
    else
      []
    end
  end

  defp swap_root_prefix(_path, _from_root, _to_root), do: []

  @spec nearest_dot_git_dir(String.t(), String.t()) :: String.t() | nil
  defp nearest_dot_git_dir(dir, stop_root) do
    cond do
      dir == stop_root or not under_git_root?(dir, stop_root) ->
        nil

      Detector.version_controlled?(dir) ->
        dir

      true ->
        parent = Path.dirname(dir)
        if parent == dir, do: nil, else: nearest_dot_git_dir(parent, stop_root)
    end
  end

  @spec project_git_of([String.t()], %{String.t() => String.t()}) ::
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp project_git_of([], _canonical_projects), do: {%{}, %{}, MapSet.new(), []}

  defp project_git_of(projects, canonical_projects) do
    {git, roots, watched, request_dirs} =
      Enum.reduce(projects, {%{}, %{}, MapSet.new(), []}, fn proj_root, acc ->
        proj_canonical = Map.get(canonical_projects, proj_root)
        put_resident_project_git(acc, proj_root, proj_canonical)
      end)

    {git, roots, watched, Enum.reverse(request_dirs)}
  end

  @spec put_resident_project_git(
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]},
          String.t(),
          String.t() | nil
        ) ::
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp put_resident_project_git(
         {git_acc, roots_acc, watched_acc, request_acc},
         proj_root,
         proj_canonical
       ) do
    case resident_git_status(proj_root) do
      {:ok, %{branch: branch, git_root: git_root} = snapshot} when is_binary(branch) ->
        scope_root = Map.get(snapshot, :entry_base_path) || git_root

        apply_resident_project_snapshot(
          {git_acc, roots_acc, watched_acc, request_acc},
          proj_root,
          proj_canonical,
          snapshot,
          scope_root,
          git_root
        )

      {:ok, %{git_root: git_root}} when is_binary(git_root) ->
        {git_acc, roots_acc, MapSet.put(watched_acc, {git_root, proj_root}),
         [{:refresh, proj_root} | request_acc]}

      _missing_or_pending ->
        {git_acc, roots_acc, watched_acc, [proj_root | request_acc]}
    end
  end

  @spec apply_resident_project_snapshot(
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]},
          String.t(),
          String.t() | nil,
          map(),
          String.t() | nil,
          String.t() | nil
        ) ::
          {%{String.t() => git()}, %{String.t() => String.t()},
           MapSet.t({String.t(), String.t() | nil}), [request_item()]}
  defp apply_resident_project_snapshot(
         {git_acc, roots_acc, watched_acc, request_acc},
         proj_root,
         proj_canonical,
         snapshot,
         scope_root,
         git_root
       )
       when is_binary(scope_root) and is_binary(git_root) do
    case owned_project_git_facts(proj_root, proj_canonical, snapshot, scope_root, git_root) do
      {:ok, facts} ->
        {Map.put(git_acc, proj_root, facts), Map.put(roots_acc, proj_root, git_root),
         MapSet.put(watched_acc, {git_root, proj_root}), request_acc}

      {:incomplete, facts} ->
        {Map.put(git_acc, proj_root, facts), Map.put(roots_acc, proj_root, git_root),
         MapSet.put(watched_acc, {git_root, proj_root}), [{:refresh, proj_root} | request_acc]}

      :ignore ->
        {git_acc, roots_acc, watched_acc, [proj_root | request_acc]}
    end
  end

  defp apply_resident_project_snapshot(
         {git_acc, roots_acc, watched_acc, request_acc},
         proj_root,
         _proj_canonical,
         _snapshot,
         _scope_root,
         _git_root
       ) do
    {git_acc, roots_acc, watched_acc, [proj_root | request_acc]}
  end

  @spec owned_project_git_facts(String.t(), String.t() | nil, map(), String.t(), String.t()) ::
          {:ok, git()} | {:incomplete, git()} | :ignore
  defp owned_project_git_facts(proj_root, proj_canonical, snapshot, scope_root, git_root) do
    if owns_git_target?(proj_root, proj_canonical, nil, git_root, canonical(git_root)) do
      project_git_facts(proj_root, proj_canonical, snapshot, scope_root, canonical(scope_root))
    else
      :ignore
    end
  end

  @spec resident_git_status(String.t()) ::
          {:ok, Minga.Git.Repo.status_snapshot()} | :pending | :not_tracked
  defp resident_git_status(root) do
    case Minga.Git.Repo.resident_status_for_path(root) do
      {:ok, _snapshot} = ok ->
        ok

      :pending ->
        :pending

      :not_tracked ->
        canonical_root = canonical(root)

        if canonical_root != Path.expand(root),
          do: Minga.Git.Repo.resident_status_for_path(canonical_root),
          else: :not_tracked
    end
  end

  @spec owns_git_target?(
          String.t(),
          String.t() | nil,
          String.t() | nil,
          String.t(),
          String.t()
        ) :: boolean()
  defp owns_git_target?(target, target_canonical, known_git_root, git_root, git_canonical) do
    path_in_git_root?(target, target_canonical, git_root, git_canonical) and
      not stricter_known_root?(known_git_root, git_root, git_canonical) and
      not stricter_tracked_root?(target, target_canonical, git_root, git_canonical) and
      not intermediate_git_boundary?(target, target_canonical, git_root, git_canonical)
  end

  @spec stricter_known_root?(String.t() | nil, String.t(), String.t()) :: boolean()
  defp stricter_known_root?(nil, _git_root, _git_canonical), do: false

  defp stricter_known_root?(known_git_root, git_root, git_canonical) do
    known_canonical = canonical(known_git_root)

    not same_root?(known_git_root, known_canonical, git_root, git_canonical) and
      not path_in_git_root?(git_root, git_canonical, known_git_root, known_canonical)
  end

  @spec stricter_tracked_root?(String.t(), String.t() | nil, String.t(), String.t()) :: boolean()
  defp stricter_tracked_root?(target, target_canonical, git_root, git_canonical) do
    case tracked_git_root(target, target_canonical) do
      nil ->
        false

      tracked_root ->
        tracked_canonical = canonical(tracked_root)

        not same_root?(tracked_root, tracked_canonical, git_root, git_canonical) and
          path_in_git_root?(tracked_root, tracked_canonical, git_root, git_canonical)
    end
  end

  @spec tracked_git_root(String.t(), String.t() | nil) :: String.t() | nil
  defp tracked_git_root(target, target_canonical) do
    case Minga.Git.Repo.tracked_git_root_for_path(target) do
      nil when is_binary(target_canonical) ->
        if target_canonical != Path.expand(target),
          do: Minga.Git.Repo.tracked_git_root_for_path(target_canonical)

      root ->
        root
    end
  end

  @spec intermediate_git_boundary?(String.t(), String.t() | nil, String.t(), String.t()) ::
          boolean()
  defp intermediate_git_boundary?(target, target_canonical, git_root, git_canonical) do
    if same_root?(target, target_canonical, git_root, git_canonical) do
      false
    else
      has_nested_dot_git?(Path.expand(target), Path.expand(git_root)) or
        (is_binary(target_canonical) and
           has_nested_dot_git?(target_canonical, git_canonical))
    end
  end

  @spec has_nested_dot_git?(String.t(), String.t()) :: boolean()
  defp has_nested_dot_git?(dir, stop_root) do
    cond do
      dir == stop_root or not under_git_root?(dir, stop_root) ->
        false

      Detector.version_controlled?(dir) ->
        true

      true ->
        parent = Path.dirname(dir)
        if parent == dir, do: false, else: has_nested_dot_git?(parent, stop_root)
    end
  end

  @spec project_git_facts(
          String.t(),
          String.t() | nil,
          map(),
          String.t(),
          String.t()
        ) :: {:ok, git()} | {:incomplete, git()} | :ignore
  defp project_git_facts(
         proj_root,
         proj_canonical,
         %{branch: branch} = snapshot,
         scope_root,
         scope_canonical
       )
       when is_binary(branch) and is_binary(scope_root) do
    cond do
      not path_in_git_root?(proj_root, proj_canonical, scope_root, scope_canonical) ->
        :ignore

      not Map.get(snapshot, :entries_complete?, true) ->
        {:incomplete, build_git_facts(branch, nil, Map.get(snapshot, :last_commit_at))}

      true ->
        changed =
          scoped_changed_count(
            snapshot.entries,
            proj_root,
            proj_canonical,
            scope_root,
            scope_canonical
          )

        {:ok, build_git_facts(branch, changed, Map.get(snapshot, :last_commit_at))}
    end
  end

  defp project_git_facts(_proj_root, _proj_canonical, _snapshot, _scope_root, _scope_canonical),
    do: :ignore

  @spec scoped_changed_count(
          term(),
          String.t(),
          String.t() | nil,
          String.t(),
          String.t()
        ) :: non_neg_integer()
  defp scoped_changed_count(entries, proj_root, proj_canonical, scope_root, scope_canonical)
       when is_list(entries) do
    matching =
      if same_root?(proj_root, proj_canonical, scope_root, scope_canonical) do
        entries
      else
        Enum.filter(
          entries,
          &entry_in_root?(&1, scope_root, scope_canonical, proj_root, proj_canonical)
        )
      end

    distinct_changed_count(matching, scope_root)
  end

  defp scoped_changed_count(_entries, _proj_root, _proj_canonical, _scope_root, _scope_canonical),
    do: 0

  @spec distinct_changed_count([term()], String.t()) :: non_neg_integer()
  defp distinct_changed_count(entries, scope_root) do
    entries
    |> Enum.map(fn
      %{path: path} when is_binary(path) -> Path.expand(path, scope_root)
      other -> other
    end)
    |> Enum.uniq()
    |> length()
  end

  @spec same_root?(String.t(), String.t() | nil, String.t(), String.t()) :: boolean()
  defp same_root?(left, left_canonical, right, right_canonical) do
    Path.expand(left) == Path.expand(right) or
      (is_binary(left_canonical) and left_canonical == right_canonical)
  end

  @spec entry_in_root?(term(), String.t(), String.t(), String.t(), String.t() | nil) ::
          boolean()
  defp entry_in_root?(%{path: entry_path}, scope_root, scope_canonical, proj_root, proj_canonical)
       when is_binary(entry_path) do
    expanded = Path.expand(entry_path, scope_root)
    canonical_entry = Path.expand(entry_path, scope_canonical)

    under_git_root?(expanded, proj_root) or
      (is_binary(proj_canonical) and under_git_root?(canonical_entry, proj_canonical))
  end

  defp entry_in_root?(_entry, _scope_root, _scope_canonical, _proj_root, _proj_canonical),
    do: false

  @spec path_in_git_root?(String.t(), String.t() | nil, String.t(), String.t()) :: boolean()
  defp path_in_git_root?(path, canonical_path, git_root, canonical_git_root) do
    under_git_root?(path, git_root) or
      (is_binary(canonical_path) and under_git_root?(canonical_path, canonical_git_root))
  end

  @spec under_git_root?(String.t(), String.t()) :: boolean()
  defp under_git_root?(path, git_root) do
    expanded_path = Path.expand(path)
    expanded_root = Path.expand(git_root)
    prefix = if expanded_root == "/", do: "/", else: expanded_root <> "/"
    expanded_path == expanded_root or String.starts_with?(expanded_path, prefix)
  end

  @spec git_statuses_from_entries(term(), String.t(), MapSet.t(String.t()) | nil) ::
          %{String.t() => String.t()}
  defp git_statuses_from_entries(entries, base, targets \\ nil)

  defp git_statuses_from_entries(entries, base, targets)
       when is_list(entries) and is_binary(base) do
    if targets != nil and MapSet.size(targets) == 0 do
      %{}
    else
      entries
      |> Enum.reduce(%{}, &reduce_git_entry(&1, &2, base, targets))
      |> Map.new(fn {abs_path, status} -> {abs_path, git_status_code(status)} end)
    end
  end

  defp git_statuses_from_entries(_entries, _base, _targets), do: %{}

  @spec reduce_git_entry(term(), %{String.t() => atom()}, String.t(), MapSet.t(String.t()) | nil) ::
          %{String.t() => atom()}
  defp reduce_git_entry(%{path: path, status: :untracked}, acc, base, %MapSet{} = targets)
       when is_binary(path) do
    if String.ends_with?(path, "/") do
      reduce_untracked_dir_entry(path, acc, base, targets)
    else
      reduce_exact_git_entry(path, :untracked, acc, base, targets)
    end
  end

  defp reduce_git_entry(%{path: path, status: status}, acc, base, targets)
       when is_binary(path) do
    reduce_exact_git_entry(path, status, acc, base, targets)
  end

  defp reduce_git_entry(_other, acc, _base, _targets), do: acc

  @spec reduce_untracked_dir_entry(
          String.t(),
          %{String.t() => atom()},
          String.t(),
          MapSet.t(String.t())
        ) :: %{String.t() => atom()}
  defp reduce_untracked_dir_entry(path, acc, base, targets) do
    abs_dir = Path.expand(path, base)
    dir_prefix = if abs_dir == "/", do: "/", else: abs_dir <> "/"

    Enum.reduce(targets, acc, fn target, inner ->
      if String.starts_with?(target, dir_prefix),
        do: merge_git_status(inner, target, :untracked),
        else: inner
    end)
  end

  @spec reduce_exact_git_entry(
          String.t(),
          atom(),
          %{String.t() => atom()},
          String.t(),
          MapSet.t(String.t()) | nil
        ) :: %{String.t() => atom()}
  defp reduce_exact_git_entry(path, status, acc, base, targets) do
    abs_path = Path.expand(path, base)

    if targets == nil or MapSet.member?(targets, abs_path) do
      merge_git_status(acc, abs_path, status)
    else
      acc
    end
  end

  @spec merge_git_status(%{String.t() => atom()}, String.t(), atom()) :: %{String.t() => atom()}
  defp merge_git_status(acc, abs_path, status) do
    if git_status_code(status) == "" do
      acc
    else
      Map.update(acc, abs_path, status, &higher_priority_status(status, &1))
    end
  end

  @spec higher_priority_status(atom(), atom()) :: atom()
  defp higher_priority_status(candidate, existing) do
    if git_status_priority(candidate) > git_status_priority(existing),
      do: candidate,
      else: existing
  end

  @spec git_status_priority(atom()) :: non_neg_integer()
  defp git_status_priority(:conflict), do: 7
  defp git_status_priority(:modified), do: 6
  defp git_status_priority(:deleted), do: 5
  defp git_status_priority(:renamed), do: 4
  defp git_status_priority(:copied), do: 3
  defp git_status_priority(:added), do: 2
  defp git_status_priority(:untracked), do: 1
  defp git_status_priority(_status), do: 0

  @spec git_status_code(atom()) :: String.t()
  defp git_status_code(:modified), do: "M"
  defp git_status_code(:added), do: "A"
  defp git_status_code(:deleted), do: "D"
  defp git_status_code(:untracked), do: "?"
  defp git_status_code(:renamed), do: "R"
  defp git_status_code(:copied), do: "C"
  defp git_status_code(:conflict), do: "!"
  defp git_status_code(_status), do: ""

  @spec announce_home_git_watches(
          watch_context(),
          MapSet.t({String.t(), String.t() | nil}),
          %{String.t() => String.t()},
          Minga.Events.registry()
        ) :: :ok
  defp announce_home_git_watches({owner, ref}, watched, project_git_roots, registry) do
    project_watched =
      Enum.map(project_git_roots, fn {proj_root, git_root} -> {git_root, proj_root} end)

    repos = Enum.uniq(MapSet.to_list(watched) ++ project_watched)

    Minga.Events.broadcast(
      :home_git_watched,
      %Minga.Events.HomeGitWatchedEvent{owner: owner, ref: ref, mode: :replace, repos: repos},
      registry
    )

    :ok
  end

  @spec merge_request_items([request_item()]) :: [{String.t(), boolean()}]
  defp merge_request_items(items) do
    {order, refresh_map} =
      Enum.reduce(items, {[], %{}}, fn item, {order_acc, map_acc} ->
        {dir, refresh?} = normalize_request_item(item)
        new_order = if Map.has_key?(map_acc, dir), do: order_acc, else: [dir | order_acc]
        {new_order, Map.update(map_acc, dir, refresh?, &(&1 or refresh?))}
      end)

    order |> Enum.reverse() |> Enum.map(&{&1, Map.fetch!(refresh_map, &1)})
  end

  @spec normalize_request_item(request_item()) :: {String.t(), boolean()}
  defp normalize_request_item({:refresh, dir}), do: {dir, true}
  defp normalize_request_item(dir) when is_binary(dir), do: {dir, false}

  @spec request_git_status(String.t(), Minga.Events.registry(), watch_context(), boolean()) :: :ok
  defp request_git_status(root, registry, watch, refresh?) do
    # A cold Home may have recent files but no open buffer or file tree yet.
    # Let the existing repository service publish its status without waiting for Git on the editor.
    if Process.whereis(Minga.Eval.TaskSupervisor) do
      Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
        ensure_git_repo(root, registry, watch, refresh?)
      end)
    end

    :ok
  end

  @spec ensure_git_repo(String.t(), Minga.Events.registry(), watch_context(), boolean()) ::
          :ok | {:ok, pid()} | {:error, term()}
  defp ensure_git_repo(root, registry, watch, refresh?) do
    case Minga.Git.root_for(root) do
      {:ok, git_root} ->
        already_tracked? = is_pid(GitRepo.lookup(git_root))
        result = GitRepo.ensure_started(git_root, root, registry)

        handle_ensure_repo_result(
          result,
          already_tracked?,
          refresh?,
          git_root,
          root,
          registry,
          watch
        )

        result

      :not_git ->
        :ok
    end
  end

  @spec handle_ensure_repo_result(
          {:ok, pid()} | {:error, term()},
          boolean(),
          boolean(),
          String.t(),
          String.t(),
          Minga.Events.registry(),
          watch_context()
        ) :: :ok
  defp handle_ensure_repo_result({:ok, pid}, true, true, git_root, root, registry, {owner, ref}) do
    maybe_refresh_incomplete_repo(pid)
    broadcast_home_git_add(owner, ref, git_root, root, registry)
  end

  defp handle_ensure_repo_result(
         {:ok, _pid},
         _already_tracked?,
         _refresh?,
         git_root,
         root,
         registry,
         {owner, ref}
       ) do
    broadcast_home_git_add(owner, ref, git_root, root, registry)
  end

  defp handle_ensure_repo_result(
         {:error, {:already_started, pid}},
         _already_tracked?,
         refresh?,
         git_root,
         root,
         registry,
         {owner, ref}
       ) do
    if refresh?, do: maybe_refresh_incomplete_repo(pid)
    broadcast_home_git_add(owner, ref, git_root, root, registry)
  end

  defp handle_ensure_repo_result(
         _error,
         _already_tracked?,
         _refresh?,
         _git_root,
         _root,
         _registry,
         _watch
       ),
       do: :ok

  @spec maybe_refresh_incomplete_repo(pid()) :: :ok
  defp maybe_refresh_incomplete_repo(pid) do
    case GitRepo.status_snapshot(pid) do
      %{entries_complete?: false} -> GitRepo.refresh(pid)
      %{branch: nil} -> GitRepo.refresh(pid)
      _complete -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  @spec broadcast_home_git_add(
          pid(),
          reference(),
          String.t(),
          String.t(),
          Minga.Events.registry()
        ) :: :ok
  defp broadcast_home_git_add(owner, ref, git_root, root, registry) do
    Minga.Events.broadcast(
      :home_git_watched,
      %Minga.Events.HomeGitWatchedEvent{
        owner: owner,
        ref: ref,
        mode: :add,
        repos: [{git_root, root}]
      },
      registry
    )
  end

  @spec build_git_facts(String.t(), non_neg_integer() | nil, integer() | nil) :: git()
  defp build_git_facts(branch, changed, at) do
    facts = %{branch: branch, changed: changed}
    if is_integer(at), do: Map.put(facts, :last_commit_at, at), else: facts
  end

  @spec launch_directory() :: String.t()
  defp launch_directory do
    case Minga.CLI.launch() do
      {:terminal, directory} -> directory
      :app -> System.user_home!()
    end
  end

  @spec recent_visits_of(place(), GenServer.server()) :: [{String.t(), non_neg_integer() | nil}]
  defp recent_visits_of(:outside, _server), do: []

  defp recent_visits_of(_place, server) do
    Minga.Project.recent_visits(server)
  catch
    :exit, _ -> []
  end

  @spec projects_of(place(), GenServer.server()) :: [{String.t(), non_neg_integer() | nil}]
  defp projects_of(:outside, server) do
    Minga.Project.recent_projects(server)
  catch
    :exit, _ -> []
  end

  defp projects_of(_place, _server), do: []
end
