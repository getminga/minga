defmodule MingaEditor.RenderModel.UI.EmptyStateBuilder do
  @moduledoc """
  Builds the project home render model, `*home*` (#4056, #6093), from workspace state, and the empty-state anatomy every empty list surface shows (`empty_list/4`).

  Pure over the `MingaEditor.State.Launchpad` snapshot and frame intent: project, git and recent data were captured when the home was entered, so no filesystem or process calls happen per frame except cheap ETS keymap reads. Every displayed shortcut is resolved exclusively through `Minga.Keymap.ShortcutDisplay` with the live leader trie.
  """

  alias Minga.Keymap.Active
  alias Minga.Keymap.Bindings
  alias Minga.Keymap.ShortcutDisplay
  alias Minga.Language.Devicon
  alias Minga.Language.Filetype
  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.EmptyState
  alias Minga.RenderModel.UI.EmptyState.Item
  alias Minga.RenderModel.UI.EmptyState.Section
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Windows

  @folder_note "Not a project folder · no .git or mix.exs marker found"

  @typedoc """
  One next step of an empty list: the command it runs and its label, with the key that runs it when the surface's own scope binds a bare key. Without a key, the key is the command's leader sequence from the live keymap.
  """
  @type step :: {atom(), String.t()} | {atom(), String.t(), String.t()}

  @doc """
  Builds the empty-state anatomy a list surface shows when it is empty (`docs/design/surfaces.md`, "Empty states and notices with actions"): what happened, why, and the next steps, with the first preselected.

  Each action's id is the command it runs, so a click sends it as the existing `execute_command` GUI action and needs no surface code. Options: `glyph:` (the state glyph before the title) and `selected:` (the preselected action, 0 by default).
  """
  @spec empty_list(String.t(), String.t(), [step()], keyword()) :: EmptyList.t()
  def empty_list(title, why, steps, opts \\ [])
      when is_binary(title) and is_binary(why) and is_list(steps) do
    %EmptyList{
      glyph: Keyword.get(opts, :glyph, ""),
      title: title,
      why: why,
      actions: next_steps(steps),
      selected: Keyword.get(opts, :selected, 0)
    }
  end

  @doc "The actions for next steps, each with its key from the live keymap unless the step names its own; a notice names its next steps with these too."
  @spec next_steps([step()]) :: [EmptyList.Action.t()]
  def next_steps(steps) when is_list(steps), do: Enum.map(steps, &action/1)

  @spec action(step()) :: EmptyList.Action.t()
  defp action({command, label}), do: action({command, label, Active.leader_key(command)})

  defp action({command, label, key})
       when is_atom(command) and is_binary(label) and is_binary(key),
       do: %EmptyList.Action{id: Atom.to_string(command), key: key, label: label}

  @spec build(Context.t()) :: EmptyState.t()
  def build(
        %Context{workspace: %{launchpad: %Launchpad{} = home}, windows: %Windows{} = windows} =
          ctx
      ) do
    case Windows.active_struct(windows) do
      %{content: {:empty, :semantic}} ->
        build_visible(ctx, home)

      _other ->
        %EmptyState{visible?: false}
    end
  end

  def build(%Context{}), do: %EmptyState{visible?: false}

  @spec build_visible(Context.t(), Launchpad.t()) :: EmptyState.t()
  defp build_visible(ctx, home) do
    editing_model = editing_model(ctx)
    platform = platform(ctx)
    trie = leader_trie(keymap_server(ctx))
    tasks = tasks(ctx, home)
    {status, note, folder_note} = header_lines(home)
    {git_branch, git_changed_count, last_commit_age} = git_header(home)
    {provider_status, model_label, thinking_label, installing_label} = provider_summary(ctx, home)
    review_count = review_count(ctx, home)
    review_label = format_review_label(review_count)

    review_shortcut =
      if review_count > 0 do
        ShortcutDisplay.format(trie, :task_review, editing_model, platform)
      else
        ""
      end

    home_title = title(home)
    composer_is_scratch? = home.place == :outside
    composer_target_label = if composer_is_scratch?, do: "Scratch", else: home_title

    composer_focus_hint =
      if editing_model == :vim and not home.composer_focused?, do: "i", else: ""

    sections = sections(home, tasks, trie, editing_model, platform)
    {needs_you_count, working_count} = summary_counts(sections)

    %EmptyState{
      visible?: true,
      place: home.place,
      focused_id: home.focused_id,
      title: home_title,
      path: display_path(home.root || home.launch_directory),
      project_icon: if(home.place == :project, do: "minga", else: ""),
      git_branch: git_branch,
      git_changed_count: git_changed_count,
      last_commit_age: last_commit_age,
      folder_note: folder_note,
      needs_you_count: needs_you_count,
      working_count: working_count,
      review_label: review_label,
      review_shortcut: review_shortcut,
      status: status,
      note: note,
      composer_focused?: home.composer_focused?,
      composer_text: home.composer_text,
      composer_target_label: composer_target_label,
      composer_is_scratch?: composer_is_scratch?,
      composer_placeholder: composer_placeholder(home.place, home_title, provider_status),
      composer_focus_hint: composer_focus_hint,
      model_label: model_label,
      thinking_label: thinking_label,
      provider_status: provider_status,
      installing_label: installing_label,
      sections: sections
    }
  end

  @doc "The buffer name the modeline shows while the home is in the active window."
  @spec buffer_name() :: String.t()
  def buffer_name, do: "*home*"

  @doc "A path as the home shows it: under the home directory it starts with `~`, as a shell prompt shows it."
  @spec display_path(String.t()) :: String.t()
  def display_path(path) when is_binary(path) do
    home = System.user_home() || ""

    cond do
      home == "" -> path
      path == home -> "~"
      String.starts_with?(path, home <> "/") -> "~" <> String.replace_prefix(path, home, "")
      true -> path
    end
  end

  @doc "Formats the Review button label: omitted when 0, singular when 1, plural otherwise."
  @spec format_review_label(non_neg_integer()) :: String.t()
  def format_review_label(0), do: ""
  def format_review_label(1), do: "Review 1 file"
  def format_review_label(count) when is_integer(count) and count > 1, do: "Review #{count} files"

  @doc "Formats the background extension install status label."
  @spec format_installing_label(non_neg_integer()) :: String.t()
  def format_installing_label(0), do: "Installing…"
  def format_installing_label(count) when count == 1, do: "Installing 1 extension…"
  def format_installing_label(count) when count > 1, do: "Installing #{count} extensions…"

  @spec title(Launchpad.t()) :: String.t()
  defp title(%Launchpad{root: nil}), do: "Minga"
  defp title(%Launchpad{root: root}), do: Path.basename(root)

  @spec header_lines(Launchpad.t()) :: {String.t(), String.t(), String.t()}
  defp header_lines(%Launchpad{place: :outside}), do: {"", "", ""}

  defp header_lines(%Launchpad{place: :folder}) do
    {"Not a project: no .git, mix.exs, package.json or other marker here.",
     "Minga uses this folder as the root for now.", @folder_note}
  end

  defp header_lines(%Launchpad{place: :project, git: nil}), do: {"", "", ""}

  defp header_lines(%Launchpad{place: :project, git: %{branch: branch, changed: changed} = git}) do
    change = if changed > 0, do: "#{changed} changed", else: ""
    age = visit_age(Map.get(git, :last_commit_at))
    commit = if age != "", do: "last commit " <> age, else: ""
    {join_meta([branch, change, commit]), "", ""}
  end

  @spec git_header(Launchpad.t()) :: {String.t(), non_neg_integer(), String.t()}
  defp git_header(%Launchpad{place: :project, git: %{branch: branch, changed: changed} = git}) do
    {branch, changed, visit_age(Map.get(git, :last_commit_at))}
  end

  defp git_header(%Launchpad{}), do: {"", 0, ""}

  @spec composer_placeholder(Launchpad.place(), String.t(), EmptyState.provider_status()) ::
          String.t()
  defp composer_placeholder(_place, _title, :none),
    do: "Ask Minga anything (connects a provider when you send)…"

  defp composer_placeholder(:outside, _title, _status),
    do: "Ask Minga anything, explore an idea, or start a Scratch task…"

  defp composer_placeholder(_place, home_title, _status),
    do: "Ask Minga about #{home_title}, plan a refactor, or fix a bug…"

  @spec provider_summary(Context.t(), Launchpad.t()) ::
          {EmptyState.provider_status(), String.t(), String.t(), String.t()}
  defp provider_summary(ctx, %Launchpad{overrides: overrides}) do
    installing_count = Map.get(ctx.intent.frame, :home_installing_count, 0)
    default_status = if installing_count > 0, do: :installing, else: :connected

    status = Map.get(overrides, :provider_status, frame_provider_status(ctx, default_status))

    installing_label =
      cond do
        is_binary(overrides[:installing_label]) ->
          overrides[:installing_label]

        status == :installing ->
          format_installing_label(installing_count)

        true ->
          ""
      end

    model_label =
      if status == :connected do
        Map.get(overrides, :model_label, Map.get(ctx.intent.frame, :home_model_label, ""))
      else
        ""
      end

    thinking_label =
      if status == :connected do
        Map.get(overrides, :thinking_label, Map.get(ctx.intent.frame, :home_thinking_label, ""))
      else
        ""
      end

    {status, model_label, thinking_label, installing_label}
  end

  @spec frame_provider_status(Context.t(), EmptyState.provider_status()) ::
          EmptyState.provider_status()
  defp frame_provider_status(ctx, default_status) do
    case Map.get(ctx.intent.frame, :home_provider_status) do
      status when status in [:none, :connected, :installing] -> status
      _other -> default_status
    end
  end

  @spec review_count(Context.t(), Launchpad.t()) :: non_neg_integer()
  defp review_count(ctx, %Launchpad{overrides: overrides}) do
    case Map.get(overrides, :review_count) do
      count when is_integer(count) and count >= 0 ->
        count

      _other ->
        Map.get(ctx.intent.frame, :home_review_count, 0)
    end
  end

  @spec sections(
          Launchpad.t(),
          [Launchpad.task()],
          Bindings.node_t() | nil,
          ShortcutDisplay.editing_model(),
          ShortcutDisplay.platform()
        ) :: [Section.t()]
  defp sections(%Launchpad{place: :outside} = home, tasks, trie, editing_model, platform) do
    primary = project_section(home, tasks)
    next_jump = length(primary.items) + 1

    [
      next_section(home, trie, editing_model, platform),
      primary,
      recent_chats_section(home, tasks, next_jump, trie, editing_model, platform)
    ]
  end

  defp sections(%Launchpad{} = home, tasks, trie, editing_model, platform) do
    primary = recent_section(home)
    next_jump = length(primary.items) + 1

    [
      next_section(home, trie, editing_model, platform),
      primary,
      recent_chats_section(home, tasks, next_jump, trie, editing_model, platform)
    ]
  end

  @spec recent_section(Launchpad.t()) :: Section.t()
  defp recent_section(%Launchpad{recents: recents, recent_visits: visits, overrides: overrides}) do
    file_meta = Map.get(overrides, :file_meta, %{})

    items =
      recents
      |> Enum.with_index(1)
      |> Enum.map(fn {path, i} ->
        {icon, color} = Devicon.icon_and_color(Filetype.detect(path))
        dir = directory(path)
        name = Path.basename(path)
        age = visit_age(Map.get(visits, path))
        extra = Map.get(file_meta, path, %{})

        %Item{
          id: Launchpad.recent_id(i),
          kind: :recent_file,
          label: name,
          detail: dir,
          meta: age,
          jump_key: Integer.to_string(i),
          icon: icon,
          icon_color: color,
          icon_kind: :file,
          dir_path: dir,
          filename: name,
          recency_label: Map.get(extra, :recency_label, age),
          git_status: Map.get(extra, :git_status, ""),
          line_hint: Map.get(extra, :line_hint, ""),
          pinned?: Map.get(extra, :pinned?, false),
          minga_edit?: Map.get(extra, :minga_edit?, false),
          error_count: Map.get(extra, :error_count, 0)
        }
      end)

    %Section{id: :recent, title: "Recent files", empty: "Nothing opened here yet.", items: items}
  end

  @spec project_section(Launchpad.t(), [Launchpad.task()]) :: Section.t()
  defp project_section(
         %Launchpad{projects: projects, project_visits: visits, overrides: overrides} = home,
         tasks
       ) do
    project_meta = Map.get(overrides, :project_meta, %{})

    task_counts =
      Enum.reduce(tasks, %{}, fn {_id, entry, root}, acc ->
        count_project_task(acc, root, Entry.state(entry))
      end)

    items =
      projects
      |> Enum.with_index(1)
      |> Enum.map(fn {root, i} ->
        canonical = Map.fetch!(home.canonical_projects, root)
        {needs_you, working} = Map.get(task_counts, canonical, {0, 0})
        age = project_age(Map.get(visits, root))
        unsaved? = Launchpad.waiting?(home, root)
        extra = Map.get(project_meta, root, %{})

        %Item{
          id: Launchpad.project_id(i),
          kind: :project,
          label: Path.basename(root),
          detail: display_path(root),
          meta:
            join_meta([
              age,
              needs_you_meta(needs_you),
              working_meta(working),
              if(unsaved?, do: "unsaved text to recover", else: "")
            ]),
          jump_key: Integer.to_string(i),
          icon_kind: :project,
          unsaved_recovery?: unsaved?,
          needs_you_count: Map.get(extra, :needs_you_count, needs_you),
          working_count: Map.get(extra, :working_count, working),
          branch: Map.get(extra, :branch, ""),
          changed_count: Map.get(extra, :changed_count, 0),
          open_files_count: Map.get(extra, :open_files_count, 0),
          recency_label: Map.get(extra, :recency_label, age)
        }
      end)

    %Section{
      id: :projects,
      title: "Recent projects",
      empty: "No projects opened yet. Create or switch to a project above.",
      items: items
    }
  end

  @spec recent_chats_section(
          Launchpad.t(),
          [Launchpad.task()],
          pos_integer(),
          Bindings.node_t() | nil,
          ShortcutDisplay.editing_model(),
          ShortcutDisplay.platform()
        ) :: Section.t()
  defp recent_chats_section(home, tasks, next_jump, trie, editing_model, platform) do
    empty_copy =
      case home.place do
        :outside -> "No conversations yet. Type a prompt to start in Scratch."
        _project_or_folder -> "No conversations in this folder yet."
      end

    chat_items =
      case Map.get(home.overrides, :recent_chats) do
        chats when is_list(chats) ->
          build_override_chat_items(chats, next_jump)

        _other ->
          build_task_chat_items(tasks, home, next_jump)
      end

    {active_items, earlier_items} =
      Enum.split_with(chat_items, &(&1.group == :active))

    ordered_chats = active_items ++ earlier_items
    active_count = length(active_items)

    items =
      case ordered_chats do
        [] ->
          []

        chats ->
          all_sessions = %Item{
            id: Launchpad.action_id(:agent_session_history),
            kind: :action,
            label: "All sessions",
            chord: ShortcutDisplay.format(trie, :agent_session_history, editing_model, platform),
            icon_kind: :sessions
          }

          Enum.reverse([all_sessions | Enum.reverse(chats)])
      end

    %Section{
      id: :recent_chats,
      title: "Recent chats",
      empty: empty_copy,
      active_count: active_count,
      items: items
    }
  end

  @spec count_project_task(map(), String.t() | nil, atom() | nil) :: map()
  defp count_project_task(acc, root, :working) when is_binary(root),
    do: Map.update(acc, root, {0, 1}, fn {n, w} -> {n, w + 1} end)

  defp count_project_task(acc, root, :needs_you) when is_binary(root),
    do: Map.update(acc, root, {1, 0}, fn {n, w} -> {n + 1, w} end)

  defp count_project_task(acc, _root, _state), do: acc

  @spec build_override_chat_items([Launchpad.chat_override()], pos_integer()) :: [Item.t()]
  defp build_override_chat_items(chats, next_jump) do
    chats
    |> Enum.with_index(next_jump)
    |> Enum.map(fn {chat, jump_idx} ->
      live_state = Map.get(chat, :live_state, :none)
      group = Map.get(chat, :group, group_for_state(live_state))
      jump_key = if jump_idx <= 9, do: Integer.to_string(jump_idx), else: nil

      %Item{
        id: Launchpad.task_id(chat.id),
        kind: :recent_chat,
        label: chat.label,
        jump_key: jump_key,
        icon_kind: :chat,
        state: token_state(live_state),
        live_state: live_state,
        group: group,
        is_scratch?: Map.get(chat, :is_scratch?, false),
        target_label: Map.get(chat, :target_label, ""),
        recency_label: Map.get(chat, :recency_label, ""),
        snippet: Map.get(chat, :snippet, "")
      }
    end)
  end

  @spec build_task_chat_items([Launchpad.task()], Launchpad.t(), pos_integer()) :: [Item.t()]
  defp build_task_chat_items(tasks, home, next_jump) do
    now = System.os_time(:millisecond)

    tasks
    |> Enum.with_index(next_jump)
    |> Enum.map(fn {{id, %Entry{} = entry, root}, jump_idx} ->
      token_st = Entry.state(entry)
      live_state = live_state(token_st)
      group = group_for_state(live_state)
      is_scratch? = is_nil(root)
      target_label = if is_scratch?, do: "Scratch", else: Path.basename(root)
      words = Entry.words(entry, now)
      jump_key = if jump_idx <= 9, do: Integer.to_string(jump_idx), else: nil
      recency = visit_age(div(entry.changed_at, 1000))

      %Item{
        id: Launchpad.task_id(id),
        kind: :recent_chat,
        label: Entry.title(entry),
        detail: words,
        meta: recency,
        jump_key: jump_key,
        icon_kind: :chat,
        state: token_st,
        live_state: live_state,
        group: group,
        is_scratch?: is_scratch?,
        target_label:
          if(home.place == :outside or is_scratch?, do: target_label, else: target_label),
        recency_label: recency,
        snippet: words
      }
    end)
  end

  @spec next_section(
          Launchpad.t(),
          Bindings.node_t() | nil,
          ShortcutDisplay.editing_model(),
          ShortcutDisplay.platform()
        ) :: Section.t()
  defp next_section(%Launchpad{} = home, trie, editing_model, platform) do
    items =
      Enum.map(Launchpad.actions(home), fn {command, label} ->
        %Item{
          id: Launchpad.action_id(command),
          kind: :action,
          label: label,
          chord: ShortcutDisplay.format(trie, command, editing_model, platform),
          icon_kind: action_icon_kind(command)
        }
      end)

    %Section{id: :next, title: "Next", items: items}
  end

  @spec summary_counts([Section.t()]) :: {non_neg_integer(), non_neg_integer()}
  defp summary_counts(sections) do
    Enum.reduce(sections, {0, 0}, fn section, {needs_acc, work_acc} ->
      Enum.reduce(section.items, {needs_acc, work_acc}, fn
        %Item{kind: :recent_chat, live_state: :needs_you}, {n, w} -> {n + 1, w}
        %Item{kind: :recent_chat, live_state: :working}, {n, w} -> {n, w + 1}
        _item, acc -> acc
      end)
    end)
  end

  @spec action_icon_kind(atom()) :: Item.icon_kind()
  defp action_icon_kind(:project_new), do: :add
  defp action_icon_kind(:project_add), do: :add
  defp action_icon_kind(:project_switch), do: :switch
  defp action_icon_kind(:find_file), do: :search
  defp action_icon_kind(:project_find_file), do: :search
  defp action_icon_kind(:toggle_file_tree), do: :tree
  defp action_icon_kind(:git_status), do: :git
  defp action_icon_kind(:task_review), do: :review
  defp action_icon_kind(:agent_session_history), do: :sessions
  defp action_icon_kind(_command), do: :action

  @spec live_state(atom() | nil) :: Item.live_state()
  defp live_state(:needs_you), do: :needs_you
  defp live_state(:working), do: :working
  defp live_state(:done), do: :done
  defp live_state(_other), do: :none

  @spec token_state(Item.live_state()) :: Minga.Design.Tokens.state_id() | nil
  defp token_state(:needs_you), do: :needs_you
  defp token_state(:working), do: :working
  defp token_state(:done), do: :done
  defp token_state(:none), do: nil

  @spec group_for_state(Item.live_state()) :: Item.group()
  defp group_for_state(state) when state in [:needs_you, :working], do: :active
  defp group_for_state(_state), do: :earlier

  @spec visit_age(non_neg_integer() | nil) :: String.t()
  defp visit_age(nil), do: ""

  defp visit_age(at) do
    seconds = max(System.os_time(:second) - at, 0)

    cond do
      seconds < 60 -> "just now"
      seconds < 3_600 -> "#{div(seconds, 60)} min ago"
      seconds < 86_400 -> "#{div(seconds, 3_600)} h ago"
      seconds < 172_800 -> "yesterday"
      true -> "#{div(seconds, 86_400)} d ago"
    end
  end

  @spec project_age(non_neg_integer() | nil) :: String.t()
  defp project_age(nil), do: ""

  defp project_age(at) do
    days = div(max(System.os_time(:second) - at, 0), 86_400)

    case days do
      0 -> "today"
      1 -> "yesterday"
      days when days in 7..13 -> "last week"
      _ -> "#{days} d ago"
    end
  end

  @spec working_meta(non_neg_integer()) :: String.t()
  defp working_meta(0), do: ""

  defp working_meta(count),
    do: "#{Minga.Design.Tokens.state(:working).tui_glyph} #{count} working"

  @spec needs_you_meta(non_neg_integer()) :: String.t()
  defp needs_you_meta(0), do: ""

  defp needs_you_meta(count),
    do: "#{Minga.Design.Tokens.state(:needs_you).tui_glyph} #{count} needs you"

  @spec join_meta([String.t()]) :: String.t()
  defp join_meta(parts), do: parts |> Enum.reject(&(&1 == "")) |> Enum.join(" · ")

  @spec tasks(Context.t(), Launchpad.t()) :: [Launchpad.task()]
  defp tasks(%Context{intent: %{frame: %{home_tasks: tasks}}}, _home) when is_list(tasks),
    do: tasks

  defp tasks(%Context{}, _home), do: []

  @spec directory(String.t()) :: String.t()
  defp directory(path) do
    case Path.dirname(path) do
      "." -> ""
      dir -> dir
    end
  end

  @spec editing_model(Context.t()) :: ShortcutDisplay.editing_model()
  defp editing_model(%Context{intent: %{frame: %{editing_model: :cua}}}), do: :cua
  defp editing_model(%Context{}), do: :vim

  @spec platform(Context.t()) :: ShortcutDisplay.platform()
  defp platform(%Context{intent: %{frame: %{capabilities: %{platform: plat}}}})
       when plat in [:macos, :gtk4, :tui, :web, :headless],
       do: plat

  defp platform(%Context{}), do: :macos

  # The keymap the frame was built with, so the home's chords match the keys this editor runs.
  @spec keymap_server(Context.t()) :: GenServer.server()
  defp keymap_server(%Context{intent: %{frame: %{keymap_server: nil}}}), do: Active
  defp keymap_server(%Context{intent: %{frame: %{keymap_server: server}}}), do: server
  defp keymap_server(%Context{}), do: Active

  @spec leader_trie(GenServer.server()) :: Bindings.node_t() | nil
  defp leader_trie(keymap) do
    Active.leader_trie(keymap)
  catch
    :exit, _ -> nil
  end
end
