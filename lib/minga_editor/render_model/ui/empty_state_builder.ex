defmodule MingaEditor.RenderModel.UI.EmptyStateBuilder do
  @moduledoc """
  Builds the project home render model, `*home*` (#4056, #6093), from workspace state, and the empty-state anatomy every empty list surface shows (`empty_list/4`).

  Pure over the `MingaEditor.State.Launchpad` snapshot and frame intent: project, git and recent data were captured when the home was entered, so no filesystem or process calls happen per frame except cheap ETS keymap reads. Every displayed shortcut is resolved exclusively through `Minga.Keymap.ShortcutDisplay` with the live leader trie.
  """

  alias Minga.Frontend.Adapter.GUI.EmptyStateEncoder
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
  alias MingaEditor.RenderPipeline.FrameIntent
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Windows

  @folder_note "Not a project folder · no .git or mix.exs marker found"
  @max_title_bytes 128
  @max_path_bytes 512
  @max_label_bytes 128
  @max_detail_bytes 256
  @max_meta_bytes 64
  @max_snippet_bytes 160
  @max_string8_bytes 255
  @max_u16 65_535
  @max_u32 4_294_967_295
  @focused_id_budget_placeholder String.duplicate("x", @max_string8_bytes)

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

  @doc """
  Returns true when the Home surface is currently displayed as the active window.

  Supports both render `Context.t()` and `EditorState.t()` so outbound action gates match the exact condition used to render Home.
  """
  @spec home_displayed?(Context.t() | EditorState.t()) :: boolean()
  def home_displayed?(%Context{workspace: %{launchpad: %Launchpad{}}, windows: %Windows{} = ws}),
    do: active_home_window?(ws)

  def home_displayed?(%{workspace: %{launchpad: %Launchpad{}, windows: %Windows{} = ws}}),
    do: active_home_window?(ws)

  def home_displayed?(_other), do: false

  @doc """
  Returns true when Home is both the active displayed window and not covered by a modal (such as `:onboarding` or `:new_project`).
  """
  @spec home_actionable?(EditorState.t()) :: boolean()
  def home_actionable?(state), do: home_displayed?(state) and no_covering_modal?(state)

  @spec no_covering_modal?(map()) :: boolean()
  defp no_covering_modal?(%{shell_runtime: %{state: %{modal: :none}}}), do: true
  defp no_covering_modal?(%{shell_runtime: %{state: %{modal: _modal}}}), do: false
  defp no_covering_modal?(_state), do: true

  @spec active_home_window?(Windows.t()) :: boolean()
  defp active_home_window?(windows),
    do: match?(%{content: {:empty, :semantic}}, Windows.active_struct(windows))

  @doc "Returns a compact dependency key for `SurfaceCache` and `EmptyStateEncoder`."
  @spec dep_key(Context.t()) :: term()
  def dep_key(
        %Context{workspace: %{launchpad: %Launchpad{} = home}, windows: %Windows{} = windows} =
          ctx
      ) do
    if active_home_window?(windows) do
      frame = ctx.intent.frame

      {
        :visible,
        home.place,
        home.root,
        home.launch_directory,
        home.focused_id,
        home.composer_focused?,
        home.composer_text,
        home.composer_generation,
        home.composer_acknowledged_edit_seq,
        home.composer_image_offer,
        Map.get(frame, :home_composer_images, []),
        home.recents,
        home.projects,
        home.recent_visits,
        home.project_visits,
        home.canonical_projects,
        home.waiting,
        home.git,
        home.git_statuses,
        home.project_git,
        home.overrides,
        frame.editing_model,
        frame.capabilities.platform,
        frame.keymap_server,
        Map.get(frame, :minute_bucket, 0),
        Map.get(frame, :home_provider_status),
        Map.get(frame, :home_model_label, ""),
        Map.get(frame, :home_thinking_label, ""),
        Map.get(frame, :home_installing_count, 0),
        Map.get(frame, :home_review_count, 0),
        Map.get(frame, :home_tasks, []),
        Map.get(frame, :home_pinned_paths),
        Map.get(frame, :home_edited_paths),
        Map.get(frame, :home_recent_locations),
        Map.get(frame, :home_file_errors),
        Map.get(frame, :home_open_files),
        Map.get(frame, :home_git_status_available?, false),
        Map.get(frame, :store_versions, %{})
      }
    else
      :hidden
    end
  end

  def dep_key(%Context{}), do: :hidden

  @spec build(Context.t()) :: EmptyState.t()
  def build(
        %Context{workspace: %{launchpad: %Launchpad{} = home}, windows: %Windows{} = windows} =
          ctx
      ) do
    if active_home_window?(windows) do
      build_visible(ctx, home)
    else
      %EmptyState{visible?: false}
    end
  end

  def build(%Context{}), do: %EmptyState{visible?: false}

  @doc "Returns the ordered recent-chat item IDs retained inside the Home wire frame budget."
  @spec retained_chat_ids(EditorState.t()) :: [String.t()]
  def retained_chat_ids(%{workspace: %{launchpad: %Launchpad{} = home}} = state) do
    model = build_visible_model(home, FrameIntent.home_facts(state))

    for %Section{id: :recent_chats, items: items} <- model.sections,
        %Item{kind: :recent_chat, id: id} <- items,
        do: id
  end

  def retained_chat_ids(_state), do: []

  @spec build_visible(Context.t(), Launchpad.t()) :: EmptyState.t()
  defp build_visible(ctx, home) do
    installing_count = Map.get(ctx.intent.frame, :home_installing_count, 0)
    default_status = if installing_count > 0, do: :installing, else: :connected

    facts = %{
      editing_model: editing_model(ctx),
      platform: platform(ctx),
      keymap_server: keymap_server(ctx),
      tasks: tasks(ctx, home),
      installing_count: installing_count,
      provider_status: frame_provider_status(ctx, default_status),
      model_label: Map.get(ctx.intent.frame, :home_model_label, ""),
      thinking_label: Map.get(ctx.intent.frame, :home_thinking_label, ""),
      composer_images: Map.get(ctx.intent.frame, :home_composer_images, []),
      review_count: Map.get(ctx.intent.frame, :home_review_count, 0),
      pinned_paths: Map.get(ctx.intent.frame, :home_pinned_paths, MapSet.new()),
      edited_paths: Map.get(ctx.intent.frame, :home_edited_paths, MapSet.new()),
      recent_locations: Map.get(ctx.intent.frame, :home_recent_locations, %{}),
      file_errors: Map.get(ctx.intent.frame, :home_file_errors, %{}),
      open_files: Map.get(ctx.intent.frame, :home_open_files, %{}),
      git_status_available?: Map.get(ctx.intent.frame, :home_git_status_available?, false),
      minute_bucket: Map.get(ctx.intent.frame, :minute_bucket, 0)
    }

    build_visible_model(home, facts)
  end

  @spec build_visible_model(Launchpad.t(), FrameIntent.home_facts()) :: EmptyState.t()
  defp build_visible_model(home, facts) do
    home =
      Launchpad.put_git_status_available(home, Map.get(facts, :git_status_available?, false))

    now_ms = Map.get(facts, :minute_bucket, 0) * 60_000
    now_s = div(now_ms, 1_000)

    editing_model = facts.editing_model
    platform = facts.platform
    trie = leader_trie(facts.keymap_server || Active)
    tasks = facts.tasks
    {status, note, folder_note} = header_lines(home, now_s)
    {git_branch, git_changed_count, last_commit_age} = git_header(home, now_s)

    {provider_status, model_label, thinking_label, installing_label} =
      provider_summary(facts, home)

    review_count = review_count(facts, home)
    review_label = format_review_label(review_count)

    review_shortcut =
      if review_count > 0 do
        format_shortcut(trie, :task_review, editing_model, platform)
      else
        ""
      end

    home_title = truncate_utf8(title(home), @max_title_bytes)
    composer_is_scratch? = home.place == :outside

    composer_target_label =
      if composer_is_scratch?,
        do: "Scratch",
        else: truncate_utf8(home_title, @max_string8_bytes)

    composer_focus_hint =
      if editing_model == :vim and not home.composer_focused?, do: "i", else: ""

    {next_sec, primary_sec} =
      base_sections(home, facts, tasks, trie, editing_model, platform, now_s)

    all_sessions = all_sessions_item(trie, editing_model, platform)

    base_model = %EmptyState{
      visible?: true,
      place: home.place,
      focused_id: bounded_id(home.focused_id),
      title: home_title,
      path: truncate_utf8(display_path(home.root || home.launch_directory), @max_path_bytes),
      project_icon: if(home.place == :project, do: "minga", else: ""),
      git_branch: truncate_utf8(git_branch, @max_title_bytes),
      git_changed_count: clamp_u32(git_changed_count),
      last_commit_age: truncate_utf8(last_commit_age, 32),
      folder_note: truncate_utf8(folder_note, @max_string8_bytes),
      needs_you_count: 0,
      working_count: 0,
      review_label: truncate_utf8(review_label, @max_meta_bytes),
      review_shortcut: review_shortcut,
      status: truncate_utf8(status, @max_detail_bytes),
      note: truncate_utf8(note, @max_detail_bytes),
      composer_focused?: home.composer_focused?,
      composer_text: "",
      composer_image_offer: home.composer_image_offer,
      composer_images: composer_image_labels(facts.composer_images),
      composer_generation: home.composer_generation,
      composer_acknowledged_edit_seq: home.composer_acknowledged_edit_seq,
      composer_target_label: composer_target_label,
      composer_is_scratch?: composer_is_scratch?,
      composer_placeholder:
        truncate_utf8(
          composer_placeholder(home.place, home_title, provider_status),
          @max_detail_bytes
        ),
      composer_focus_hint: composer_focus_hint,
      model_label: truncate_utf8(model_label, @max_title_bytes),
      thinking_label: truncate_utf8(thinking_label, 32),
      provider_status: provider_status,
      installing_label: truncate_utf8(installing_label, @max_title_bytes),
      sections: [next_sec, primary_sec, empty_chats_section(home, all_sessions)]
    }

    # Reserve max focused_id (and Vim's focus hint) so focus changes never evict rows.
    budget_model = %{
      base_model
      | focused_id: @focused_id_budget_placeholder,
        composer_focus_hint: if(editing_model == :vim, do: "i", else: "")
    }

    chat_budget =
      max(EmptyState.max_non_composer_bytes() - EmptyStateEncoder.payload_bytes(budget_model), 0)

    next_jump = length(primary_sec.items) + 1

    chats_section =
      recent_chats_section(home, tasks, next_jump, all_sessions, chat_budget, now_ms)

    sections = [next_sec, primary_sec, chats_section]
    {needs_you_count, working_count} = summary_counts(sections)

    retained_chat_ids =
      for %Item{kind: :recent_chat, id: id} <- chats_section.items,
          do: id

    visible_ids = Launchpad.item_ids(home, retained_chat_ids)

    focused_id =
      if is_binary(home.focused_id) and home.focused_id in visible_ids do
        bounded_id(home.focused_id)
      else
        nil
      end

    %{
      base_model
      | focused_id: focused_id,
        composer_text: clamp_utf8(home.composer_text, EmptyState.max_composer_bytes()),
        needs_you_count: clamp_u16(needs_you_count),
        working_count: clamp_u16(working_count),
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

  @spec header_lines(Launchpad.t(), integer()) :: {String.t(), String.t(), String.t()}
  defp header_lines(%Launchpad{place: :outside}, _now_s), do: {"", "", ""}

  defp header_lines(%Launchpad{place: :folder}, _now_s) do
    {"Not a project: no .git, mix.exs, package.json or other marker here.",
     "Minga uses this folder as the root for now.", @folder_note}
  end

  defp header_lines(%Launchpad{place: :project, git: nil}, _now_s), do: {"", "", ""}

  defp header_lines(
         %Launchpad{place: :project, git: %{branch: branch, changed: changed} = git},
         now_s
       ) do
    change = if is_integer(changed) and changed > 0, do: "#{changed} changed", else: ""
    age = visit_age(Map.get(git, :last_commit_at), now_s)
    commit = if age != "", do: "last commit " <> age, else: ""
    {join_meta([branch, change, commit]), "", ""}
  end

  @spec git_header(Launchpad.t(), integer()) :: {String.t(), non_neg_integer(), String.t()}
  defp git_header(
         %Launchpad{place: :project, git: %{branch: branch, changed: changed} = git},
         now_s
       )
       when is_integer(changed) do
    {branch, changed, visit_age(Map.get(git, :last_commit_at), now_s)}
  end

  defp git_header(%Launchpad{}, _now_s), do: {"", 0, ""}

  @spec composer_placeholder(Launchpad.place(), String.t(), EmptyState.provider_status()) ::
          String.t()
  defp composer_placeholder(_place, _title, :none),
    do: "Ask Minga anything (connects a provider when you send)…"

  defp composer_placeholder(:outside, _title, _status),
    do: "Ask Minga anything, explore an idea, or start a Scratch task…"

  defp composer_placeholder(_place, home_title, _status),
    do: "Ask Minga about #{home_title}, plan a refactor, or fix a bug…"

  @spec composer_image_labels([{pos_integer(), String.t()}]) :: [{pos_integer(), String.t()}]
  defp composer_image_labels(images),
    do: for({id, name} <- images, do: {id, truncate_utf8(name, @max_string8_bytes)})

  @spec provider_summary(FrameIntent.home_facts(), Launchpad.t()) ::
          {EmptyState.provider_status(), String.t(), String.t(), String.t()}
  defp provider_summary(facts, %Launchpad{overrides: overrides}) do
    status = Map.get(overrides, :provider_status, facts.provider_status)

    installing_label =
      cond do
        is_binary(overrides[:installing_label]) ->
          overrides[:installing_label]

        status == :installing and facts.installing_count > 0 ->
          format_installing_label(facts.installing_count)

        status == :installing ->
          "Checking models…"

        true ->
          ""
      end

    model_label =
      if status == :connected do
        Map.get(overrides, :model_label, facts.model_label)
      else
        ""
      end

    thinking_label =
      if status == :connected do
        Map.get(overrides, :thinking_label, facts.thinking_label)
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

  @spec review_count(FrameIntent.home_facts(), Launchpad.t()) :: non_neg_integer()
  defp review_count(facts, %Launchpad{overrides: overrides}) do
    case Map.get(overrides, :review_count) do
      count when is_integer(count) and count >= 0 ->
        count

      _other ->
        facts.review_count
    end
  end

  @spec base_sections(
          Launchpad.t(),
          FrameIntent.home_facts(),
          [Launchpad.task()],
          Bindings.node_t() | nil,
          ShortcutDisplay.editing_model(),
          ShortcutDisplay.platform(),
          integer()
        ) :: {Section.t(), Section.t()}
  defp base_sections(
         %Launchpad{place: :outside} = home,
         facts,
         tasks,
         trie,
         editing_model,
         platform,
         now_s
       ) do
    {
      next_section(home, trie, editing_model, platform),
      project_section(home, tasks, facts, now_s)
    }
  end

  defp base_sections(%Launchpad{} = home, facts, _tasks, trie, editing_model, platform, now_s) do
    {
      next_section(home, trie, editing_model, platform),
      recent_section(home, facts, now_s)
    }
  end

  @spec recent_section(Launchpad.t(), FrameIntent.home_facts(), integer()) :: Section.t()
  defp recent_section(
         %Launchpad{recents: recents, recent_visits: visits, overrides: overrides} = home,
         facts,
         now_s
       ) do
    file_meta = Map.get(overrides, :file_meta, %{})
    pinned_paths = Map.get(facts, :pinned_paths, MapSet.new())
    edited_paths = Map.get(facts, :edited_paths, MapSet.new())
    recent_locations = Map.get(facts, :recent_locations, %{})
    file_errors = Map.get(facts, :file_errors, %{})

    items =
      recents
      |> Enum.take(EmptyState.max_primary_rows())
      |> Enum.with_index(1)
      |> Enum.map(fn {path, i} ->
        {icon, color} = Devicon.icon_and_color(Filetype.detect(path))
        dir = truncate_utf8(directory(path), @max_detail_bytes)
        name = truncate_utf8(Path.basename(path), @max_label_bytes)
        age = visit_age(Map.get(visits, path), now_s)
        extra = Map.get(file_meta, path, %{})
        candidates = Launchpad.recent_candidate_paths(home, path)
        live_git_status = first_match(candidates, home.git_statuses, "")
        live_line_hint = format_line_hint(first_match(candidates, recent_locations, nil))
        live_pinned? = Enum.any?(candidates, &MapSet.member?(pinned_paths, &1))
        live_minga_edit? = Enum.any?(candidates, &MapSet.member?(edited_paths, &1))
        live_error_count = first_match(candidates, file_errors, 0)

        %Item{
          id: Launchpad.recent_id(i),
          kind: :recent_file,
          label: name,
          detail: dir,
          meta: truncate_utf8(age, @max_meta_bytes),
          jump_key: Integer.to_string(i),
          icon: truncate_utf8(icon, 16),
          icon_color: color,
          icon_kind: :file,
          dir_path: dir,
          filename: name,
          recency_label: truncate_utf8(Map.get(extra, :recency_label, age), 32),
          git_status: truncate_utf8(Map.get(extra, :git_status, live_git_status), 16),
          line_hint: truncate_utf8(Map.get(extra, :line_hint, live_line_hint), 32),
          pinned?: Map.get(extra, :pinned?, live_pinned?),
          minga_edit?: Map.get(extra, :minga_edit?, live_minga_edit?),
          error_count: clamp_u16(Map.get(extra, :error_count, live_error_count))
        }
      end)

    %Section{id: :recent, title: "Recent files", empty: "Nothing opened here yet.", items: items}
  end

  @spec project_section(Launchpad.t(), [Launchpad.task()], FrameIntent.home_facts(), integer()) ::
          Section.t()
  defp project_section(
         %Launchpad{projects: projects, project_visits: visits, overrides: overrides} = home,
         tasks,
         facts,
         now_s
       ) do
    project_meta = Map.get(overrides, :project_meta, %{})
    open_files = Map.get(facts, :open_files, %{})

    task_counts =
      Enum.reduce(tasks, %{}, fn {_id, entry, root}, acc ->
        count_project_task(acc, root, Entry.state(entry))
      end)

    items =
      projects
      |> Enum.take(EmptyState.max_primary_rows())
      |> Enum.with_index(1)
      |> Enum.map(fn {root, i} ->
        canonical = Map.get(home.canonical_projects, root, root)
        {needs_you, working} = Map.get(task_counts, canonical, {0, 0})
        age = project_age(Map.get(visits, root), now_s)
        unsaved? = Launchpad.waiting?(home, root)
        extra = Map.get(project_meta, root, %{})
        git = Map.get(home.project_git, root)
        live_branch = if git, do: git.branch, else: ""
        live_changed = if git, do: Map.get(git, :changed) || 0, else: 0
        live_open_files = Map.get(open_files, root, 0)

        %Item{
          id: Launchpad.project_id(i),
          kind: :project,
          label: truncate_utf8(Path.basename(root), @max_label_bytes),
          detail: truncate_utf8(display_path(root), @max_detail_bytes),
          meta:
            truncate_utf8(
              join_meta([
                age,
                needs_you_meta(needs_you),
                working_meta(working),
                if(unsaved?, do: "unsaved text to recover", else: "")
              ]),
              @max_meta_bytes
            ),
          jump_key: Integer.to_string(i),
          icon_kind: :project,
          unsaved_recovery?: unsaved?,
          needs_you_count: clamp_u16(Map.get(extra, :needs_you_count, needs_you)),
          working_count: clamp_u16(Map.get(extra, :working_count, working)),
          branch: truncate_utf8(Map.get(extra, :branch, live_branch), 64),
          changed_count: clamp_u32(Map.get(extra, :changed_count, live_changed)),
          open_files_count: clamp_u16(Map.get(extra, :open_files_count, live_open_files)),
          recency_label: truncate_utf8(Map.get(extra, :recency_label, age), 32)
        }
      end)

    %Section{
      id: :projects,
      title: "Recent projects",
      empty: "No projects opened yet. Create or switch to a project above.",
      items: items
    }
  end

  @spec first_match([String.t()], map(), term()) :: term()
  defp first_match(candidates, map, default) when map_size(map) > 0 do
    Enum.find_value(candidates, default, &Map.get(map, &1))
  end

  defp first_match(_candidates, _map, default), do: default

  @spec format_line_hint(non_neg_integer() | nil) :: String.t()
  defp format_line_hint(line) when is_integer(line) and line >= 0, do: "Ln #{line + 1}"
  defp format_line_hint(_line), do: ""

  @spec all_sessions_item(
          Bindings.node_t() | nil,
          ShortcutDisplay.editing_model(),
          ShortcutDisplay.platform()
        ) :: Item.t()
  defp all_sessions_item(trie, editing_model, platform) do
    %Item{
      id: Launchpad.action_id(:agent_session_history),
      kind: :action,
      label: "All sessions",
      chord: format_shortcut(trie, :agent_session_history, editing_model, platform),
      icon_kind: :sessions
    }
  end

  @spec empty_chats_section(Launchpad.t(), Item.t()) :: Section.t()
  defp empty_chats_section(home, all_sessions) do
    %Section{
      id: :recent_chats,
      title: "Recent chats",
      empty: chats_empty_copy(home.place),
      active_count: 0,
      items: [all_sessions]
    }
  end

  @spec recent_chats_section(
          Launchpad.t(),
          [Launchpad.task()],
          pos_integer(),
          Item.t(),
          non_neg_integer(),
          integer()
        ) :: Section.t()
  defp recent_chats_section(home, tasks, next_jump, all_sessions, chat_budget, now_ms) do
    ordered_chats =
      home
      |> Launchpad.order_chats(tasks)
      |> Enum.with_index(next_jump)
      |> Enum.map(&build_ordered_chat_item(&1, now_ms))
      |> Enum.filter(&(byte_size(&1.id) <= @max_string8_bytes))
      |> take_chats_within_budget(chat_budget)

    active_count = Enum.count(ordered_chats, &(&1.group == :active))
    items = Enum.reverse([all_sessions | Enum.reverse(ordered_chats)])

    %Section{
      id: :recent_chats,
      title: "Recent chats",
      empty: chats_empty_copy(home.place),
      active_count: clamp_u16(active_count),
      items: items
    }
  end

  @spec chats_empty_copy(Launchpad.place()) :: String.t()
  defp chats_empty_copy(:outside),
    do: "No conversations yet. Type a prompt to start in Scratch."

  defp chats_empty_copy(_project_or_folder),
    do: "No conversations in this folder yet."

  @spec take_chats_within_budget([Item.t()], non_neg_integer()) :: [Item.t()]
  defp take_chats_within_budget(items, budget) do
    max_chats = min(EmptyState.max_recent_chats(), EmptyState.max_section_items() - 1)

    {kept, _used, _count} =
      Enum.reduce_while(items, {[], 0, 0}, fn item, {acc, used, count} ->
        item_bytes = EmptyStateEncoder.item_wire_bytes(item)

        if count < max_chats and used + item_bytes <= budget do
          {:cont, {[item | acc], used + item_bytes, count + 1}}
        else
          {:halt, {acc, used, count}}
        end
      end)

    Enum.reverse(kept)
  end

  @spec count_project_task(map(), String.t() | nil, atom() | nil) :: map()
  defp count_project_task(acc, root, :working) when is_binary(root),
    do: Map.update(acc, root, {0, 1}, fn {n, w} -> {n, w + 1} end)

  defp count_project_task(acc, root, :needs_you) when is_binary(root),
    do: Map.update(acc, root, {1, 0}, fn {n, w} -> {n + 1, w} end)

  defp count_project_task(acc, _root, _state), do: acc

  @spec build_ordered_chat_item({Launchpad.ordered_chat(), pos_integer()}, integer()) :: Item.t()
  defp build_ordered_chat_item({{:override, chat}, jump_idx}, _now_ms) do
    live_state = Map.get(chat, :live_state, :none)
    group = Map.get(chat, :group, Launchpad.chat_group(live_state))
    jump_key = if jump_idx <= 9, do: Integer.to_string(jump_idx), else: nil

    %Item{
      id: Launchpad.task_id(chat.id),
      kind: :recent_chat,
      label: truncate_utf8(chat.label, @max_label_bytes),
      jump_key: jump_key,
      icon_kind: :chat,
      state: token_state(live_state),
      live_state: live_state,
      group: group,
      is_scratch?: Map.get(chat, :is_scratch?, false),
      target_label: truncate_utf8(Map.get(chat, :target_label, ""), @max_meta_bytes),
      recency_label: truncate_utf8(Map.get(chat, :recency_label, ""), 32),
      snippet: truncate_utf8(Map.get(chat, :snippet, ""), @max_snippet_bytes)
    }
  end

  defp build_ordered_chat_item({{:task, {id, %Entry{} = entry, root}}, jump_idx}, now_ms) do
    token_st = Entry.state(entry)
    live_state = live_state(token_st)
    group = Launchpad.chat_group(live_state)
    is_scratch? = is_nil(root)
    target_label = if is_scratch?, do: "Scratch", else: Path.basename(root)
    words = Entry.words(entry, now_ms)
    jump_key = if jump_idx <= 9, do: Integer.to_string(jump_idx), else: nil
    recency = visit_age(div(entry.changed_at, 1000), div(now_ms, 1000))

    %Item{
      id: Launchpad.task_id(id),
      kind: :recent_chat,
      label: truncate_utf8(Entry.title(entry), @max_label_bytes),
      detail: truncate_utf8(words, @max_snippet_bytes),
      meta: truncate_utf8(recency, @max_meta_bytes),
      jump_key: jump_key,
      icon_kind: :chat,
      state: token_st,
      live_state: live_state,
      group: group,
      is_scratch?: is_scratch?,
      target_label: truncate_utf8(target_label, @max_meta_bytes),
      recency_label: truncate_utf8(recency, 32),
      snippet: truncate_utf8(words, @max_snippet_bytes)
    }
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
          chord: format_shortcut(trie, command, editing_model, platform),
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
  defp action_icon_kind(:git_status_toggle), do: :git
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

  @spec visit_age(non_neg_integer() | nil, integer()) :: String.t()
  defp visit_age(nil, _now_s), do: ""

  defp visit_age(at, now_s) do
    seconds = max(div(now_s, 60) - div(at, 60), 0) * 60

    cond do
      seconds < 60 -> "just now"
      seconds < 3_600 -> "#{div(seconds, 60)} min ago"
      seconds < 86_400 -> "#{div(seconds, 3_600)} h ago"
      seconds < 172_800 -> "yesterday"
      true -> "#{div(seconds, 86_400)} d ago"
    end
  end

  @spec project_age(non_neg_integer() | nil, integer()) :: String.t()
  defp project_age(nil, _now_s), do: ""

  defp project_age(at, now_s) do
    days = div(max(div(now_s, 60) - div(at, 60), 0), 1_440)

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

  @doc "Resolves the frontend platform from frame capabilities, defaulting to `:macos`."
  @spec platform(Context.t()) :: ShortcutDisplay.platform()
  def platform(%Context{intent: %{frame: %{capabilities: %{platform: plat}}}})
      when plat in [:macos, :gtk4, :tui, :web, :headless],
      do: plat

  def platform(%Context{}), do: :macos

  @doc "Returns the keymap server the frame was built with, defaulting to `Minga.Keymap.Active`."
  @spec keymap_server(Context.t()) :: GenServer.server()
  def keymap_server(%Context{intent: %{frame: %{keymap_server: nil}}}), do: Active
  def keymap_server(%Context{intent: %{frame: %{keymap_server: server}}}), do: server
  def keymap_server(%Context{}), do: Active

  @doc "Reads the live leader trie from `keymap`, returning `nil` if the server is unavailable."
  @spec leader_trie(GenServer.server()) :: Bindings.node_t() | nil
  def leader_trie(keymap) do
    Active.leader_trie(keymap)
  catch
    :exit, _ -> nil
  end

  @spec format_shortcut(
          Bindings.node_t() | nil,
          atom(),
          ShortcutDisplay.editing_model(),
          ShortcutDisplay.platform()
        ) :: String.t()
  defp format_shortcut(trie, command, editing_model, platform) do
    trie
    |> ShortcutDisplay.format(command, editing_model, platform)
    |> truncate_utf8(@max_meta_bytes)
  end

  @spec bounded_id(String.t() | nil) :: String.t() | nil
  defp bounded_id(nil), do: nil
  defp bounded_id(id) when is_binary(id) and byte_size(id) <= @max_string8_bytes, do: id
  defp bounded_id(_id), do: nil

  @spec clamp_u16(term()) :: non_neg_integer()
  defp clamp_u16(n) when is_integer(n), do: n |> max(0) |> min(@max_u16)
  defp clamp_u16(_other), do: 0

  @spec clamp_u32(term()) :: non_neg_integer()
  defp clamp_u32(n) when is_integer(n), do: n |> max(0) |> min(@max_u32)
  defp clamp_u32(_other), do: 0

  @spec truncate_utf8(String.t(), pos_integer()) :: String.t()
  defp truncate_utf8(text, max_bytes) when is_binary(text) and byte_size(text) <= max_bytes,
    do: text

  defp truncate_utf8(text, max_bytes) when is_binary(text) and max_bytes > 3 do
    clamp_utf8(text, max_bytes - byte_size("…")) <> "…"
  end

  defp truncate_utf8(text, max_bytes) when is_binary(text), do: clamp_utf8(text, max_bytes)

  @spec clamp_utf8(String.t(), non_neg_integer()) :: String.t()
  defp clamp_utf8(text, max_bytes) when is_binary(text) and byte_size(text) <= max_bytes,
    do: text

  defp clamp_utf8(text, max_bytes) when is_binary(text) do
    text
    |> binary_part(0, max_bytes)
    |> trim_invalid_utf8_suffix()
  end

  @spec trim_invalid_utf8_suffix(binary()) :: String.t()
  defp trim_invalid_utf8_suffix(<<>>), do: ""

  defp trim_invalid_utf8_suffix(prefix) do
    if String.valid?(prefix) do
      prefix
    else
      prefix |> binary_part(0, byte_size(prefix) - 1) |> trim_invalid_utf8_suffix()
    end
  end
end
