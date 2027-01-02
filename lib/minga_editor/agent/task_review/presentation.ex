defmodule MingaEditor.Agent.TaskReview.Presentation do
  @moduledoc "The logical Review document and its semantic presentation. Both source text and native fields are emitted from the same rows."

  alias Minga.Core.Color
  alias Minga.Core.Decorations
  alias Minga.Core.Face
  alias Minga.Core.Unicode
  alias Minga.Design.Tokens
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.RenderModel.AgentLabel
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.UI.Theme

  @chrome_first 0xFFFFFFF0

  @type group_id ::
          {:file, :unreviewed | :kept | :rejected | :unavailable | :outcome, Path.t()}
          | {:section, :kept | :rejected}
  @type node_id :: tuple()
  @type action :: {:select, TaskReview.key()} | {:disclose, group_id()} | {:command, atom()}
  @type targets :: %{
          optional(non_neg_integer()) => [{non_neg_integer(), pos_integer(), action()}]
        }
  @type role ::
          :plain
          | :connector
          | :title
          | :meta
          | :section
          | :file
          | :done
          | :blocked
          | :key
          | :primary_key
          | :keep_key
          | :reject_key
          | :action
          | :primary_action
          | :position
          | :current
          | :hunk
          | :added
          | :removed
          | :diff_code
          | :addition
          | :removal
          | {:state, Tokens.state_id()}
  @typep part ::
           {String.t(), role()}
           | {String.t(), role(), action()}
           | {String.t(), role(), action(), boolean()}
  @typep band :: :header | :selected | :added | :removed
  @typep row ::
           {[part()], boolean(), band() | nil}
           | {node_id(), node_id() | nil, atom(), map(), row()}
  @typep span :: {non_neg_integer(), non_neg_integer(), pos_integer(), role()}

  @type field :: %{
          text: String.t(),
          role: role(),
          range: {non_neg_integer(), non_neg_integer()},
          action: action() | nil,
          requires_current?: boolean()
        }
  @type document_node :: %{
          id: node_id(),
          parent: node_id() | nil,
          kind: atom(),
          line: non_neg_integer(),
          fields: [field()],
          data: map()
        }

  @enforce_keys [
    :text,
    :cursor_row,
    :spans,
    :targets,
    :bands,
    :nodes,
    :by_line,
    :chrome_by_line,
    :by_id,
    :groups,
    :changes
  ]
  defstruct @enforce_keys ++ [generation: nil, offer: nil]

  @type t :: %__MODULE__{
          text: String.t(),
          cursor_row: non_neg_integer(),
          spans: [span()],
          targets: targets(),
          bands: %{non_neg_integer() => band()},
          nodes: [document_node()],
          by_line: tuple(),
          chrome_by_line: %{non_neg_integer() => document_node()},
          by_id: %{node_id() => non_neg_integer()},
          groups: %{group_id() => FoldRange.t()},
          changes: %{TaskReview.key() => non_neg_integer()},
          generation: pos_integer() | nil,
          offer: non_neg_integer() | nil
        }

  @spec build(TaskReview.t(), keyword()) :: t()
  def build(%TaskReview{} = review, opts \\ []) do
    pin_summary? = Keyword.get(opts, :pin_summary?, false)
    pending_files = Enum.chunk_by(review.pending, &elem(&1, 1))
    paths = inventory(review, pending_files)
    outcomes = decisions(review.decisions)

    header_fields =
      if review.multiple_agents? do
        [
          {"*minga-review*", :title},
          {" · " <> AgentLabel.short(title(review, paths)), :title},
          {" · SPC a r", :meta}
        ]
      else
        [{"*minga-review*", :title}, {" · SPC a r", :meta}]
      end

    task_chrome = task_rows(review, paths, pin_summary?)

    chrome_rows =
      [
        tag(
          {:header},
          nil,
          :header,
          {header_fields, false, :header}
        )
        | shortcuts(review, pin_summary?)
      ] ++ if(pin_summary?, do: task_chrome, else: [])

    {_chrome_text, {_, _, _, _, _, chrome_nodes}} =
      Enum.map_reduce(chrome_rows, {@chrome_first, 0, [], %{}, %{}, []}, &emit_row/2)

    chrome_nodes = Enum.reverse(chrome_nodes)

    body_rows =
      List.flatten([
        if(pin_summary?, do: [], else: task_chrome),
        tag_rows({:outcome}, nil, :outcome, outcome(review, outcomes, pin_summary?)),
        pending_rows(review, pending_files, pin_summary?),
        unavailable_rows(review),
        decision_rows(review, outcomes, pin_summary?)
      ])

    rows = if pin_summary?, do: drop_leading_blank(body_rows), else: body_rows

    {text, {_line, cursor, spans, targets, bands, nodes}} =
      Enum.map_reduce(rows, {0, 0, [], %{}, %{}, []}, &emit_row/2)

    body_nodes = Enum.reverse(nodes)
    nodes = chrome_nodes ++ body_nodes
    {groups, changes} = index_nodes(body_nodes, pin_summary?)

    %__MODULE__{
      text: IO.iodata_to_binary(Enum.intersperse(text, "\n")),
      cursor_row: cursor,
      spans: spans,
      targets: targets,
      bands: bands,
      nodes: nodes,
      by_line: List.to_tuple(body_nodes),
      chrome_by_line: Map.new(chrome_nodes, &{&1.line, &1}),
      by_id: Map.new(nodes, &{&1.id, &1.line}),
      groups: groups,
      changes: changes
    }
  end

  @doc "Moves the logical selection without changing any buffer bytes, hit ranges or node identities."
  @spec select(t(), TaskReview.key() | nil) :: t()
  def select(view, key) do
    bands =
      case Map.get(view.bands, view.cursor_row) do
        :selected -> Map.delete(view.bands, view.cursor_row)
        _ -> view.bands
      end

    case Map.fetch(view.changes, key) do
      {:ok, line} -> %{view | cursor_row: line, bands: Map.put(bands, line, :selected)}
      :error -> %{view | bands: bands}
    end
  end

  @doc "Assigns presentation and consent identities when a document is committed."
  @spec commit(t(), pos_integer(), pos_integer()) :: t()
  def commit(view, generation, offer), do: %{view | generation: generation, offer: offer}

  @doc "Changes consent without replacing the document; zero means no current decision authority."
  @spec reoffer(t(), non_neg_integer()) :: t()
  def reoffer(view, offer), do: %{view | offer: offer}

  @doc "Returns the change owning a logical row, including the signed preview of that change."
  @spec change_at(t(), non_neg_integer()) :: TaskReview.key() | nil
  def change_at(view, line) do
    case node_at(view, line) do
      %{id: {:change, key}} -> key
      %{parent: {:change, key}} -> key
      _ -> nil
    end
  end

  @doc "Resolves a semantic pointer field without client interpretation of the text."
  @spec field_action(t(), non_neg_integer(), non_neg_integer()) :: action() | nil
  def field_action(view, line, index) do
    with %{fields: fields} <- node_at(view, line),
         %{action: action} <- Enum.at(fields, index) do
      action
    else
      _ -> nil
    end
  end

  @doc "Returns a logical row in constant time, independent of the number of changes."
  @spec node_at(t(), non_neg_integer()) :: document_node() | nil
  def node_at(view, line) when line >= 0 and line < tuple_size(view.by_line),
    do: elem(view.by_line, line)

  def node_at(view, line) when line >= @chrome_first,
    do: Map.get(view.chrome_by_line, line)

  def node_at(_view, _line), do: nil

  @spec index_nodes([document_node()], boolean()) :: {map(), map()}
  defp index_nodes(nodes, pin_summary?) do
    {groups, changes, _group} =
      Enum.reduce(nodes, {%{}, %{}, nil}, fn
        %{kind: :section, id: {:section, section} = id, line: line}, {groups, changes, _}
        when section in [:kept, :rejected] ->
          {groups, changes, {id, line}}

        %{kind: :file, parent: {:section, section} = id, line: line},
        {groups, changes, {id, first} = group}
        when section in [:kept, :rejected] ->
          {Map.put(groups, id, FoldRange.new!(first, line)), changes, group}

        %{kind: :file, id: {:file, :unreviewed, _} = id, line: line}, {groups, changes, _} ->
          if pin_summary?,
            do: {groups, changes, nil},
            else: {groups, changes, {id, line}}

        %{kind: :change, id: {:change, key}, parent: id, line: line},
        {groups, changes, {id, first} = group} ->
          {Map.put(groups, id, FoldRange.new!(first, line)), Map.put(changes, key, line), group}

        %{kind: :change, id: {:change, key}, line: line}, {groups, changes, group} ->
          {groups, Map.put(changes, key, line), group}

        %{kind: :diff, line: line}, {groups, changes, {id, first} = group} ->
          {Map.put(groups, id, FoldRange.new!(first, line)), changes, group}

        %{kind: :diff}, {groups, changes, group} ->
          {groups, changes, group}

        _, {groups, changes, _} ->
          {groups, changes, nil}
      end)

    {groups, changes}
  end

  @spec action_at(targets(), non_neg_integer(), non_neg_integer()) :: action() | nil
  def action_at(targets, line, byte) do
    Enum.find_value(Map.get(targets, line, []), fn {first, last, action} ->
      if first <= byte and byte < last, do: action
    end)
  end

  @spec decorate(Decorations.t(), t(), Theme.t()) :: Decorations.t()
  def decorate(decs, %__MODULE__{spans: spans} = view, theme) do
    faces = faces(theme)

    decs =
      decs
      |> Decorations.remove_group(:task_review)
      |> decorate_backgrounds(view, theme)

    Enum.reduce(spans, decs, fn {line, first, last, role}, acc ->
      Decorations.highlight_group(acc, :task_review, {line, first}, {line, last},
        style: Map.fetch!(faces, role),
        priority: 1
      )
    end)
  end

  @doc "Repaints row selection without rebuilding the document's text or field highlights."
  @spec decorate_backgrounds(Decorations.t(), t(), Theme.t()) :: Decorations.t()
  def decorate_backgrounds(decs, %__MODULE__{bands: bands}, theme) do
    added_bg = Color.interpolate(theme.editor.bg, theme.git.added_fg, 0.15)
    removed_bg = Color.interpolate(theme.editor.bg, theme.git.deleted_fg, 0.15)

    backgrounds =
      Map.new(bands, fn
        {line, :header} -> {line, theme.popup.bg}
        {line, :selected} -> {line, Theme.role_color(theme, :minga_shade)}
        {line, :added} -> {line, added_bg}
        {line, :removed} -> {line, removed_bg}
      end)

    Decorations.put_generated_row_backgrounds(decs, backgrounds)
  end

  @spec inventory(TaskReview.t(), [[TaskReview.entry()]]) ::
          MapSet.t(Path.t())
  defp inventory(review, pending_files) do
    paths =
      Enum.reduce(pending_files, MapSet.new(review.unavailable), fn [{_, path, _, _, _} | _],
                                                                    acc ->
        MapSet.put(acc, path)
      end)

    Enum.reduce(review.decisions, paths, fn {path, _, _, _}, acc -> MapSet.put(acc, path) end)
  end

  @spec title(TaskReview.t(), MapSet.t(Path.t())) :: String.t()
  defp title(%TaskReview{} = review, paths) do
    title = one_line(review.title)

    if String.downcase(title) in [
         "",
         "new agent",
         "new task",
         "new background agent",
         "minga task",
         "untitled task",
         "untitled agent"
       ] do
      if MapSet.size(paths) == 1 do
        path = Enum.at(paths, 0)
        "Changes to #{one_line(Path.basename(path))}"
      else
        "Agent · #{review.task |> one_line() |> String.slice(0, 20)}"
      end
    else
      title
    end
  end

  @spec task_rows(TaskReview.t(), MapSet.t(Path.t()), boolean()) :: [row()]
  defp task_rows(
         %TaskReview{pending: [], decisions: [], unavailable: [], verification: nil},
         _paths,
         _pin_summary?
       ),
       do: []

  defp task_rows(review, paths, pin_summary?) do
    {mark, status} =
      case review.status do
        {nil, _elapsed} ->
          {[], "Starting"}

        {state, elapsed} ->
          token = Tokens.state(state)
          {[{token.tui_glyph <> " ", {:state, state}}], token.word <> age(elapsed)}

        nil ->
          {[], nil}
      end

    celebration = celebration_parts(review, pin_summary?)

    summary_parts =
      case {pin_summary?, TaskReview.active_stop(review)} do
        {true, {stop_index, total_stops, _path, _entries}} ->
          [
            {"  ", :plain},
            {"Stop #{stop_index} of #{total_stops}", :current, {:command, :timeline_browse_files},
             false},
            {" · " <> count(MapSet.size(paths), "file"), :meta}
            | summary_totals(review)
          ]

        _ ->
          summary = Enum.reject([status, count(MapSet.size(paths), "file")], &is_nil/1)
          [{"  " <> Enum.join(summary, " · "), :meta} | summary_totals(review)]
      end

    [
      tag(
        {:task},
        nil,
        :task,
        {[{"  ", :plain} | mark] ++ [{title(review, paths), :title}] ++ celebration, false, nil}
      ),
      tag({:summary}, {:task}, :summary, {summary_parts ++ progress(review), false, nil})
      | verification_rows(review)
    ]
  end

  @spec celebration_parts(TaskReview.t(), boolean()) :: [part()]
  defp celebration_parts(review, true) do
    if review.celebrate? and review.pending == [] and review.unavailable == [] and
         not TaskReview.verification_failed?(review) and match?({:done, _}, review.status) and
         review.decisions != [] do
      [{" " <> Tokens.voice(:done), :done}]
    else
      []
    end
  end

  defp celebration_parts(_review, false), do: []

  @spec verification_rows(TaskReview.t()) :: [row()]
  defp verification_rows(%TaskReview{verification: nil}), do: []

  defp verification_rows(%TaskReview{verification: verification}) do
    mark =
      case verification.status do
        :failed ->
          token = Tokens.state(:failed)
          [{token.tui_glyph <> " ", {:state, :failed}}]

        :running ->
          token = Tokens.state(:working)
          [{token.tui_glyph <> " ", {:state, :working}}]

        :passed ->
          token = Tokens.state(:done)
          [{token.tui_glyph <> " ", {:state, :done}}]

        :unknown ->
          [{"○ ", :meta}]
      end

    summary_part =
      case verification.summary do
        text when is_binary(text) and text != "" ->
          [{" · " <> elide(one_line(text), 48), :meta}]

        _ ->
          []
      end

    action = {:command, :task_review_verification}

    parts =
      [{"  ", :plain} | mark] ++
        [{verification.label, :current}] ++
        summary_part ++
        [
          {"  ", :plain},
          {"v", :key, action, false},
          {" View output", :action, action, false}
        ]

    [tag({:verification}, {:task}, :summary, {parts, false, nil})]
  end

  @spec drop_leading_blank([row()]) :: [row()]
  defp drop_leading_blank([{[], _, nil} | rest]), do: drop_leading_blank(rest)
  defp drop_leading_blank(rows), do: rows

  @spec progress(TaskReview.t()) :: [part()]
  defp progress(review) do
    {kept, rejected} = decisions(review.decisions)
    total = length(review.pending) + kept + rejected

    cond do
      total == 0 ->
        []

      rejected > 0 ->
        [{" · #{kept} of #{total} changes kept", :meta}, {" · #{rejected} rejected", :meta}]

      true ->
        [{" · #{kept} of #{total} changes kept", :meta}]
    end
  end

  @spec age(non_neg_integer()) :: String.t()
  defp age(ms) when ms < 60_000, do: " just now"
  defp age(ms) when ms < 3_600_000, do: " #{div(ms, 60_000)} min ago"
  defp age(ms) when ms < 86_400_000, do: " #{div(ms, 3_600_000)} h ago"
  defp age(ms), do: " #{div(ms, 86_400_000)} d ago"

  @typep counts :: Minga.Buffer.ReviewHunks.counts()

  @spec summary_totals(TaskReview.t()) :: [part()]
  defp summary_totals(review) do
    {expected, known, added, removed} =
      Enum.reduce(review.decisions, {length(review.pending), 0, 0, 0}, &add_decision_count/2)

    totals = {known, added, removed}

    case Enum.reduce(review.pending, totals, &add_pending_count/2) do
      {0, _, _} ->
        []

      {^expected, added, removed} when review.unavailable == [] ->
        line_totals({added, removed}, " · ")

      {_, added, removed} ->
        line_totals({added, removed}, " · Known ")
    end
  end

  @typep summary_tally ::
           {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @spec add_decision_count(TaskReview.file_decision(), summary_tally()) :: summary_tally()
  defp add_decision_count(
         {_, kept, rejected, {kept_lines, {known, added, removed}}},
         {e, n, a, r}
       ) do
    case kept_lines do
      {ka, kr} -> {e + kept + rejected, n + known + kept, a + added + ka, r + removed + kr}
      nil -> {e + kept + rejected, n + known, a + added, r + removed}
    end
  end

  @spec add_pending_count(
          TaskReview.entry(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
        ) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp add_pending_count({_, _, _, _, {_, {_, added, removed}, _}}, {n, a, r}),
    do: {n + 1, a + added, r + removed}

  defp add_pending_count(_entry, counts), do: counts

  @spec line_totals(counts() | nil, String.t()) :: [part()]
  defp line_totals(nil, _separator), do: []

  defp line_totals({added, removed}, separator),
    do: [{separator, :meta}, {"+#{added}", :addition}, {" −#{removed}", :removal}]

  @spec decisions([TaskReview.file_decision()]) :: {non_neg_integer(), non_neg_integer()}
  defp decisions(files) do
    Enum.reduce(files, {0, 0}, fn {_, kept, rejected, _}, {k, r} -> {k + kept, r + rejected} end)
  end

  @spec outcome(TaskReview.t(), {non_neg_integer(), non_neg_integer()}, boolean()) :: [row()]
  defp outcome(%TaskReview{pending: [_ | _]}, _decisions, _pin_summary?), do: []

  defp outcome(%TaskReview{unavailable: [_ | _]}, _decisions, _pin_summary?),
    do: [blank(), row("Review incomplete", :blocked, nil, true)]

  defp outcome(%TaskReview{decisions: []}, _decisions, _pin_summary?) do
    [
      row("Nothing to review.", :title),
      row("Minga’s changes appear here when an agent finishes or asks you to look.", :meta),
      blank(),
      shortcut_row([{"SPC a l", "Show agents", :primary_key, :agent_tasks, false}], true),
      shortcut_row([{"SPC a t", "New background agent", :key, :agent_new_task, false}])
    ]
  end

  defp outcome(_review, _decisions, true), do: []

  defp outcome(review, {kept, rejected}, false) do
    {message, role} =
      cond do
        TaskReview.verification_failed?(review) ->
          {"Verification failed.", {:state, :failed}}

        match?({:done, _}, review.status) ->
          {if(review.celebrate?, do: Tokens.voice(:done), else: "All changes reviewed."), :done}

        true ->
          {"Changes reviewed. Task outcome unknown.", :meta}
      end

    [
      blank(),
      row(message, role, nil, true),
      {[{"  Kept #{kept}", :addition}, {" · ", :meta}, {"Rejected #{rejected}", :removal}], false,
       nil},
      row("Nothing left to decide.", :meta)
    ]
  end

  @typep shortcut ::
           {String.t(), String.t(), :key | :primary_key | :keep_key | :reject_key, atom(),
            boolean()}

  @spec shortcuts(TaskReview.t(), boolean()) :: [row()]
  defp shortcuts(review, pin_summary?),
    do:
      tag_rows(
        {:actions},
        {:header},
        :actions,
        Enum.map(shortcut_groups(review, pin_summary?), &shortcut_row/1)
      )

  @doc "Stationary terminal hints use the same offers as the painted actions."
  @spec footer(TaskReview.t()) :: {String.t(), String.t()}
  def footer(review) do
    [primary | _] = shortcut_groups(review, false)
    hints = for {key, label, _, _, _} <- primary, do: {key, label}

    {Enum.map_join(hints, "  ", fn {key, label} -> key <> " " <> label end),
     Enum.map_join(hints, " ", &elem(&1, 0))}
  end

  @spec shortcut_groups(TaskReview.t(), boolean()) :: [[shortcut()]]
  defp shortcut_groups(
         %TaskReview{pending: [], unavailable: [], decisions: [_ | _]},
         _pin_summary?
       ),
       do: [[{"↩", "Reply to Minga", :key, :task_review_jump, false}, close_shortcut()]]

  defp shortcut_groups(%TaskReview{pending: []}, _pin_summary?), do: [[close_shortcut()]]

  defp shortcut_groups(%TaskReview{} = review, true) do
    preview_ready? = TaskReview.has_preview?(review, review.selected)

    keep_all =
      if review.unavailable == [] and map_size(review.file_diff_errors) == 0,
        do: [{"Y", "Keep all", :key, :task_review_keep_all, false}],
        else: []

    skip =
      case TaskReview.active_stop(review) do
        {_, total, _, _} when total > 1 ->
          [{"s", "Skip", :key, :task_review_skip_file, false}]

        _ ->
          []
      end

    files = [{"] F", "Files", :key, :timeline_browse_files, false}]

    keep_reject =
      if preview_ready? do
        [
          {"y", "Keep", :keep_key, :task_review_keep, true},
          {"n", "Reject", :reject_key, :task_review_reject, true}
        ]
      else
        []
      end

    decisions = keep_reject ++ skip ++ keep_all ++ files

    close = close_shortcut()

    locations =
      if Enum.any?(review.pending, fn {_, _, position, _, _} -> position != nil end),
        do: [{"↩", "Go to", :key, :task_review_jump, true}, close],
        else: [close]

    diff_label = if review.diffs_hidden?, do: "Diff", else: "Hide diff"
    diff = [{"=", diff_label, :key, :task_review_diff, true}]

    next =
      if match?([_, _ | _], review.pending),
        do: [{"]h", "Next", :key, :task_review_next, false}],
        else: []

    previous = if next != [], do: [{"[h", "Prev", :key, :task_review_previous, false}], else: []
    talk = {"Tab", "Talk", :key, :task_review_conversation, false}
    quickfix = {":Minga review", "Quickfix", :key, :task_review_quickfix, false}

    [decisions ++ locations, diff ++ next ++ previous ++ [talk, quickfix]]
  end

  defp shortcut_groups(%TaskReview{} = review, false) do
    keep_all =
      if review.unavailable == [],
        do: [{"Y", "Keep all", :key, :task_review_keep_all, false}],
        else: []

    diff = if review.inline_diff, do: "Hide diff", else: "Diff"

    decisions = [
      {"y", "Keep", :keep_key, :task_review_keep, true},
      {"n", "Reject", :reject_key, :task_review_reject, true},
      {"=", diff, :key, :task_review_diff, true} | keep_all
    ]

    close = close_shortcut()

    locations =
      if Enum.any?(review.pending, fn {_, _, position, _, _} -> position != nil end),
        do: [{"↩", "Go to", :key, :task_review_jump, true}, close],
        else: [close]

    next =
      if match?([_, _ | _], review.pending),
        do: [{"]h", "Next", :key, :task_review_next, false}],
        else: []

    previous = if next != [], do: [{"[h", "Prev", :key, :task_review_previous, false}], else: []
    talk = {"Tab", "Talk", :key, :task_review_conversation, false}

    quickfix = {":Minga review", "Quickfix", :key, :task_review_quickfix, false}
    [decisions ++ next ++ locations, previous ++ [talk, quickfix]]
  end

  @spec close_shortcut() :: shortcut()
  defp close_shortcut, do: {"q", "Close", :key, :task_review_close, false}

  @spec shortcut_row([shortcut()], boolean()) :: row()
  defp shortcut_row(shortcuts, selected? \\ false) do
    [_leading_space | parts] =
      Enum.flat_map(shortcuts, fn {key, label, role, command, requires_current?} ->
        action = {:command, command}
        label_role = if role == :key, do: :action, else: :primary_action

        [
          {" ", :plain},
          {key, role, action, requires_current?},
          {" " <> label, label_role, action, requires_current?}
        ]
      end)

    {parts, selected?, if(selected?, do: :selected, else: :header)}
  end

  @spec pending_rows(TaskReview.t(), [[TaskReview.entry()]], boolean()) :: [row()]
  defp pending_rows(_review, [], _pin_summary?), do: []

  defp pending_rows(review, _files, true) do
    case TaskReview.active_stop(review) do
      {_stop_index, _total_stops, path, stop_entries} ->
        tour_stop_rows(path, stop_entries, review)

      nil ->
        []
    end
  end

  defp pending_rows(review, files, false) do
    heading = "Unreviewed · #{count(length(review.pending), "change")}"
    scope = " / #{count(length(files), "file")}"
    last = length(files) - 1

    [
      blank(),
      tag(
        {:section, :unreviewed},
        {:task},
        :section,
        {[{heading, :section}, {scope, :meta}], false, nil}
      )
      | Enum.flat_map(Enum.with_index(files), fn {file, index} ->
          file_rows(file, review, index == last)
        end)
    ]
  end

  @spec tour_stop_rows(Path.t(), [TaskReview.entry()], TaskReview.t()) :: [row()]
  defp tour_stop_rows(path, entries, review) do
    hunk_count = length(entries)
    created? = Enum.any?(entries, fn {_, _, _, _, {created?, _, _}} -> created? end)
    badge = if created?, do: "new · #{count(hunk_count, "hunk")}", else: count(hunk_count, "hunk")
    totals = tour_file_totals(entries)
    id = {:file, :unreviewed, path}

    file_parts =
      [
        {display_path(path, review.root), :file},
        {"  ", :plain},
        {badge, if(created?, do: :addition, else: :meta)}
      ] ++ totals

    file_row =
      tag(
        id,
        {:section, :unreviewed},
        :file,
        {file_parts, false, nil},
        %{new_file: created?, count: hunk_count}
      )

    hunk_rows = Enum.flat_map(entries, &tour_hunk_rows(&1, review))
    [file_row | hunk_rows]
  end

  @spec tour_file_totals([TaskReview.entry()]) :: [part()]
  defp tour_file_totals(entries) do
    case Enum.reduce(entries, {0, 0, 0}, &add_pending_count/2) do
      {0, _, _} -> []
      {_, added, removed} -> line_totals({added, removed}, " · ")
    end
  end

  @spec tour_hunk_rows(TaskReview.entry(), TaskReview.t()) :: [row()]
  defp tour_hunk_rows({key, path, position, _, detail}, review) do
    selected? = key == review.selected
    action = {:select, key}
    diff_lines = tour_hunk_diff_lines(review, key)
    {header_parts, body_lines} = tour_hunk_header(diff_lines, position, detail, action)

    change =
      tag(
        {:change, key},
        {:file, :unreviewed, path},
        :change,
        {header_parts, selected?, if(selected?, do: :selected)},
        %{position: position}
      )

    diff_nodes =
      body_lines
      |> Enum.with_index()
      |> Enum.map(fn {line, index} ->
        tag({:diff, key, index}, {:change, key}, :diff, diff_row(line))
      end)

    [change | diff_nodes]
  end

  @spec tour_hunk_diff_lines(TaskReview.t(), TaskReview.key()) :: [TaskReview.diff_line()]
  defp tour_hunk_diff_lines(
         %TaskReview{diffs_hidden?: true, file_diff_errors: file_diff_errors},
         key
       ) do
    case Map.fetch(file_diff_errors, key) do
      {:ok, reason} -> [{:note, reason}]
      :error -> []
    end
  end

  defp tour_hunk_diff_lines(
         %TaskReview{
           file_diffs: file_diffs,
           file_diff_errors: file_diff_errors,
           inline_diff: inline_diff
         },
         key
       ) do
    case Map.fetch(file_diffs, key) do
      {:ok, lines} -> lines
      :error -> preview_fallback_lines(file_diff_errors, inline_diff, key)
    end
  end

  @spec preview_fallback_lines(
          %{optional(TaskReview.key()) => String.t()},
          {TaskReview.key(), [TaskReview.diff_line()]} | nil,
          TaskReview.key()
        ) :: [TaskReview.diff_line()]
  defp preview_fallback_lines(file_diff_errors, inline_diff, key) do
    case Map.fetch(file_diff_errors, key) do
      {:ok, reason} -> [{:note, reason}]
      :error -> inline_diff_for_key(inline_diff, key)
    end
  end

  @spec inline_diff_for_key({TaskReview.key(), [TaskReview.diff_line()]} | nil, TaskReview.key()) ::
          [TaskReview.diff_line()]
  defp inline_diff_for_key({key, lines}, key), do: lines
  defp inline_diff_for_key(_other, _key), do: []

  @spec tour_hunk_header(
          [TaskReview.diff_line()],
          Minga.Buffer.Document.position() | nil,
          Minga.Buffer.Process.task_review_detail(),
          action()
        ) :: {[part()], [TaskReview.diff_line()]}
  defp tour_hunk_header([{:hunk, header} | rest], _position, detail, action) do
    {[
       {"@@ " <> header, :hunk, action},
       {"  ", :plain, action},
       {describe_change(detail), :meta, action}
     ], rest}
  end

  defp tour_hunk_header(other, {line, col}, detail, action) do
    {[
       {"L#{line + 1}:#{col + 1} ", :position, action},
       {describe_change(detail), :current, action}
     ], other}
  end

  defp tour_hunk_header(other, nil, detail, action) do
    {[{describe_change(detail), :current, action}], other}
  end

  @spec file_rows([TaskReview.entry()], TaskReview.t(), boolean()) :: [row()]
  defp file_rows([{_, path, _, _, _} | _] = file, review, last?) do
    count = length(file)
    created? = Enum.any?(file, fn {_, _, _, _, {created?, _, _}} -> created? end)
    tag = if created?, do: "new · #{count}", else: Integer.to_string(count)
    branch = if last?, do: "└─ ", else: "├─ "
    indent = if last?, do: "   ", else: "│  "

    id = {:file, :unreviewed, path}

    heading =
      file_header_rows(branch, path, review.root, [
        {tag, if(created?, do: :addition, else: :meta)}
      ])
      |> Enum.map(fn {parts, cursor, band} ->
        [{mark, _} | rest] = parts

        tag(
          id,
          {:section, :unreviewed},
          :file,
          {[{mark, :connector, {:disclose, id}} | rest], cursor, band},
          %{new_file: created?, count: count}
        )
      end)

    changes =
      file
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {entry, index} ->
        change_rows(entry, review, indent, index == count)
      end)

    heading ++ changes
  end

  @spec change_rows(TaskReview.entry(), TaskReview.t(), String.t(), boolean()) :: [row()]
  defp change_rows({key, path, position, _, detail}, review, indent, last?) do
    branch = indent <> if(last?, do: "└─", else: "├─")
    selected? = key == review.selected
    description = {describe_change(detail), :current}

    tail =
      case position do
        {line, col} -> [{"L#{line + 1}:#{col + 1} ", :position}, description]
        nil -> [description]
      end

    parts = [{branch <> " ", :connector} | tail]
    action = {:select, key}

    change =
      tag(
        {:change, key},
        {:file, :unreviewed, path},
        :change,
        {Enum.map(parts, fn {text, role} -> {text, role, action} end), selected?,
         if(selected?, do: :selected)},
        %{position: position}
      )

    preview =
      case review.inline_diff do
        {^key, diff} ->
          diff
          |> Enum.with_index()
          |> Enum.map(fn {line, index} ->
            tag({:diff, key, index}, {:change, key}, :diff, diff_row(line))
          end)

        _ ->
          []
      end

    [change | preview]
  end

  @spec describe_change(Minga.Buffer.Process.task_review_detail()) :: String.t()
  defp describe_change({true, {_, added, 0}, _}), do: "created · #{count(added, "line")}"
  defp describe_change({_, {0, 0, 0}, _}), do: "no visible text change"
  defp describe_change({_, {1, added, 0}, _}), do: "added #{count(added, "line")}"
  defp describe_change({_, {1, 0, removed}, _}), do: "removed #{count(removed, "line")}"

  defp describe_change({_, {1, added, removed}, _}),
    do: "replaced #{count(removed, "line")} with #{added}"

  defp describe_change({_, {hunks, added, removed}, _}),
    do: "#{count(hunks, "hunk")} +#{added} −#{removed}"

  defp describe_change({_, nil, :deletion}), do: "removed text"
  defp describe_change({_, nil, :unlocated}), do: "no visible location"

  defp describe_change({_, nil, {:snippet, sample}}) do
    text =
      sample
      |> :binary.split("\n", [:global, :trim_all])
      |> Enum.find_value("", fn line ->
        case one_line(line) do
          "" -> nil
          text -> text
        end
      end)

    if text == "", do: "whitespace change", else: elide(text, 16)
  end

  @spec diff_row(TaskReview.diff_line()) :: row()
  defp diff_row({:added, text}), do: diff_row("+ ", text, :added)
  defp diff_row({:removed, text}), do: diff_row("- ", text, :removed)
  defp diff_row({:hunk, text}), do: row("@@ " <> text, :hunk, nil, false, "   ")
  defp diff_row({:note, text}), do: row(text, :hunk, nil, false, "   ")

  @spec diff_row(String.t(), String.t(), :added | :removed) :: row()
  defp diff_row(sign, text, role),
    do: {[{"   ", :plain}, {sign, role}, {text, :diff_code}], false, role}

  @spec unavailable_rows(TaskReview.t()) :: [row()]
  defp unavailable_rows(%TaskReview{unavailable: []}), do: []

  defp unavailable_rows(%TaskReview{unavailable: paths, root: root}) do
    [
      blank(),
      tag(
        {:section, :unavailable},
        {:task},
        :section,
        row("History unavailable · #{count(length(paths), "file")}", :section)
      )
      | Enum.flat_map(paths, fn path ->
          file_header_rows("─ ", path, root, [])
          |> Enum.map(&tag({:file, :unavailable, path}, {:section, :unavailable}, :file, &1))
        end)
    ]
  end

  @spec decision_rows(TaskReview.t(), {non_neg_integer(), non_neg_integer()}, boolean()) ::
          [row()]
  defp decision_rows(%TaskReview{decisions: []}, _totals, _pin_summary?), do: []

  defp decision_rows(%TaskReview{pending: [], unavailable: []} = review, {kept, rejected}, true) do
    groups = decision_bucket_groups(review, {kept, rejected})

    strand =
      if kept > 0,
        do: [
          tag(
            {:strand, 0},
            {:task},
            :hint,
            row("Kept lines stay marked until your next commit.", :meta, nil, false, "")
          )
        ],
        else: []

    groups ++ strand
  end

  defp decision_rows(%TaskReview{pending: [], unavailable: []} = review, {kept, _}, false) do
    outcomes =
      Enum.flat_map(review.decisions, fn {path, kept, rejected,
                                          {kept_lines, {known, rej_added, rej_removed}}} ->
        {mark, role} = if kept > 0, do: {"✓ ", :addition}, else: {"– ", :meta}
        totals = outcome_line_totals(kept, rejected, kept_lines, known, rej_added, rej_removed)

        file_header_rows(
          mark,
          path,
          review.root,
          [{file_outcome(kept, rejected), role} | totals],
          role
        )
        |> Enum.map(&tag({:file, :outcome, path}, {:task}, :file, &1))
      end)

    strand =
      if kept > 0,
        do: [blank(), row("Kept lines stay marked", :meta), row("until your next commit.", :meta)],
        else: []

    [blank() | outcomes] ++ tag_rows({:strand}, {:task}, :hint, strand)
  end

  defp decision_rows(_review, _totals, true), do: []

  defp decision_rows(review, {kept, rejected}, false),
    do: decision_bucket_groups(review, {kept, rejected})

  @spec decision_bucket_groups(TaskReview.t(), {non_neg_integer(), non_neg_integer()}) :: [row()]
  defp decision_bucket_groups(review, {kept, rejected}) do
    kept_rows =
      for {path, n, _, {lines, _}} <- review.decisions, n > 0 do
        {path, [{Integer.to_string(n), :meta} | line_totals(lines, " · ")]}
      end

    rejected_rows =
      for {path, _, n, {_, {known, added, removed}}} <- review.decisions, n > 0 do
        totals = if known == n, do: line_totals({added, removed}, " · "), else: []
        {path, [{Integer.to_string(n), :meta} | totals]}
      end

    decision_group("Kept", kept, kept_rows, review.root) ++
      decision_group("Rejected", rejected, rejected_rows, review.root)
  end

  @spec outcome_line_totals(
          non_neg_integer(),
          non_neg_integer(),
          counts() | nil,
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: [part()]
  defp outcome_line_totals(kept, rejected, kept_lines, known, rej_added, rej_removed) do
    kept_counts = if kept > 0, do: kept_lines
    rej_counts = if rejected > 0 and known == rejected, do: {rej_added, rej_removed}

    case {kept_counts, rej_counts} do
      {{ka, kr}, {ra, rr}} -> line_totals({ka + ra, kr + rr}, " · ")
      {{ka, kr}, nil} when rejected == 0 -> line_totals({ka, kr}, " · ")
      {nil, {ra, rr}} when kept == 0 -> line_totals({ra, rr}, " · ")
      _ -> []
    end
  end

  @spec file_outcome(non_neg_integer(), non_neg_integer()) :: String.t()
  defp file_outcome(1, 0), do: "kept"
  defp file_outcome(0, 1), do: "rejected"
  defp file_outcome(kept, 0), do: "#{kept} kept"
  defp file_outcome(0, rejected), do: "#{rejected} rejected"
  defp file_outcome(kept, rejected), do: "#{kept} kept/#{rejected} rejected"

  @spec decision_group(
          String.t(),
          non_neg_integer(),
          [{Path.t(), [{String.t(), role()}]}],
          Path.t() | nil
        ) ::
          [row()]
  defp decision_group(_label, 0, [], _root), do: []

  defp decision_group(label, count, files, root) do
    section = if label == "Kept", do: :kept, else: :rejected
    last = length(files) - 1

    rows =
      Enum.flat_map(Enum.with_index(files), fn {{path, status}, index} ->
        mark = if index == last, do: "└─ ", else: "├─ "

        file_header_rows(mark, path, root, status)
        |> Enum.map(&tag({:file, section, path}, {:section, section}, :file, &1))
      end)

    [
      blank(),
      tag(
        {:section, section},
        {:task},
        :section,
        row("#{label} · #{count(count, "change")}", :section, nil, false, "")
      )
      | rows
    ]
  end

  @spec file_header_rows(String.t(), String.t(), Path.t() | nil, [{String.t(), role()}], role()) ::
          [row()]
  defp file_header_rows(mark, path, root, status, mark_role \\ :meta) do
    tail = if status == [], do: [], else: [{"  ", :plain} | status]

    [
      {[
         {mark, if(mark_role == :meta, do: :connector, else: mark_role)},
         {display_path(path, root), :file} | tail
       ], false, nil}
    ]
  end

  @spec elide(String.t(), pos_integer()) :: String.t()
  defp elide(text, width) do
    if Unicode.display_width(text) <= width,
      do: text,
      else: Unicode.truncate_display_width(text, width - 1) <> "…"
  end

  @spec blank() :: row()
  defp blank, do: {[], false, nil}

  @spec row(String.t(), role(), band() | nil, boolean(), String.t()) :: row()
  defp row(text, role, band \\ nil, cursor? \\ false, indent \\ "  "),
    do: {[{indent, :plain}, {text, role}], cursor?, band}

  @spec tag(node_id(), node_id() | nil, atom(), row(), map()) :: row()
  defp tag(id, parent, kind, row, data \\ %{}), do: {id, parent, kind, data, row}

  @spec tag_rows(node_id(), node_id() | nil, atom(), [row()]) :: [row()]
  defp tag_rows(id, parent, kind, rows) do
    Enum.with_index(rows, fn row, index ->
      tag(Tuple.insert_at(id, tuple_size(id), index), parent, row_kind(kind, row), row)
    end)
  end

  @spec row_kind(atom(), row()) :: atom()
  defp row_kind(:outcome, {parts, _, _}) do
    if Enum.any?(parts, &match?({_, _, {:command, _}, _}, &1)),
      do: :empty_action,
      else: :outcome
  end

  defp row_kind(kind, _row), do: kind

  @spec count(non_neg_integer(), String.t()) :: String.t()
  defp count(1, noun), do: "1 #{noun}"
  defp count(number, noun), do: "#{number} #{noun}s"

  @spec display_path(Path.t(), Path.t() | nil) :: String.t()
  defp display_path(path, nil), do: one_line(path)

  defp display_path(path, root) do
    label =
      case Minga.Session.ReviewIndex.root_for_path(path) do
        sibling when is_binary(sibling) and sibling != root ->
          Path.basename(sibling) <> ":" <> Path.relative_to(path, sibling)

        _ ->
          Path.relative_to(path, root)
      end

    one_line(label)
  end

  @spec one_line(String.t()) :: String.t()
  defp one_line(text), do: text |> String.replace(~r/[\x00-\x1F\x7F]+/, " ") |> String.trim()

  @typep emission ::
           {non_neg_integer(), non_neg_integer(), [span()], targets(),
            %{non_neg_integer() => band()}, [document_node()]}
  @typep row_emission ::
           {non_neg_integer(), non_neg_integer(), [span()],
            [{non_neg_integer(), pos_integer(), action()}]}

  @spec emit_row(row(), emission()) :: {iodata(), emission()}
  defp emit_row(
         {id, parent, kind, data, {parts, cursor?, band}},
         {line, cursor, spans, targets, bands, nodes}
       ) do
    {fields, {_, _, spans, hits}} =
      Enum.map_reduce(parts, {0, 0, spans, []}, fn part, acc -> emit_part(part, acc, line) end)

    text = Enum.map(fields, & &1.text)
    node = %{id: id, parent: parent, kind: kind, line: line, fields: fields, data: data}
    targets = if hits == [], do: targets, else: Map.put(targets, line, hits)
    bands = if band, do: Map.put(bands, line, band), else: bands

    {text, {line + 1, if(cursor?, do: line, else: cursor), spans, targets, bands, [node | nodes]}}
  end

  defp emit_row(row, {line, _, _, _, _, _} = acc),
    do: emit_row(tag({:space, line}, nil, :space, row), acc)

  @spec emit_part(part(), row_emission(), non_neg_integer()) :: {field(), row_emission()}
  defp emit_part(part, {byte, col, spans, hits}, line) do
    text = elem(part, 0)
    role = elem(part, 1)
    action = if tuple_size(part) >= 3, do: elem(part, 2)
    requires_current? = tuple_size(part) == 4 and elem(part, 3)
    last_byte = byte + byte_size(text)
    last_col = col + String.length(text)

    spans =
      if role != :plain and col < last_col,
        do: [{line, col, last_col, role} | spans],
        else: spans

    hits = if action, do: [{byte, last_byte, action} | hits], else: hits

    field = %{
      text: text,
      role: role,
      range: {byte, last_byte},
      action: action,
      requires_current?: requires_current?
    }

    {field, {last_byte, last_col, spans, hits}}
  end

  @spec faces(Theme.t()) :: %{optional(role()) => Face.t()}
  defp faces(theme) do
    fg = theme.editor.fg
    muted = Theme.role_color(theme, :text_muted)
    accent = Theme.role_color(theme, :minga)
    added = theme.git.added_fg
    removed = theme.git.deleted_fg

    faces = %{
      title: %Face{name: "task_review.title", fg: fg, bold: true},
      meta: %Face{name: "task_review.meta", fg: muted},
      connector: %Face{name: "task_review.connector", fg: muted},
      section: %Face{name: "task_review.section", fg: fg, bold: true},
      file: %Face{name: "task_review.file", fg: fg, bold: true},
      done: %Face{name: "task_review.done", fg: Theme.state_color(theme, :done), bold: true},
      blocked: %Face{
        name: "task_review.blocked",
        fg: Theme.state_color(theme, :needs_you),
        bold: true
      },
      key: %Face{name: "task_review.key", fg: accent, bold: true},
      primary_key: %Face{name: "task_review.primary_key", fg: accent, bold: true},
      keep_key: %Face{name: "task_review.keep_key", fg: added, bold: true},
      reject_key: %Face{name: "task_review.reject_key", fg: removed, bold: true},
      action: %Face{name: "task_review.action", fg: muted},
      primary_action: %Face{name: "task_review.primary_action", fg: fg, bold: true},
      position: %Face{name: "task_review.position", fg: muted},
      current: %Face{name: "task_review.current", fg: fg, bold: true},
      hunk: %Face{name: "task_review.diff.hunk", fg: accent, bold: true},
      addition: %Face{name: "task_review.addition", fg: added},
      removal: %Face{name: "task_review.removal", fg: removed},
      added: %Face{name: "task_review.diff.added_sign", fg: added, bold: true},
      removed: %Face{name: "task_review.diff.removed_sign", fg: removed, bold: true},
      diff_code: %Face{name: "task_review.diff.code", fg: fg}
    }

    Enum.reduce(Tokens.state_ids(), faces, fn state, acc ->
      Map.put(acc, {:state, state}, %Face{
        name: "task_review.state",
        fg: Theme.state_color(theme, state)
      })
    end)
  end
end
