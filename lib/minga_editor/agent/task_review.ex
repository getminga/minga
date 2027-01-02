defmodule MingaEditor.Agent.TaskReview do
  @moduledoc "The task review tree. File history supplies offers; the tree records completed decisions and never decides from a line number."

  alias Minga.Buffer.Document
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.UndoHistory
  alias Minga.Design.Tokens

  @type key :: {pid(), UndoHistory.review_location()}
  @type entry ::
          {key(), String.t(), Document.position() | nil, BufferProcess.review_target(),
           BufferProcess.task_review_detail()}
  @type decision :: :keep | :reject
  @type location :: MingaEditor.Quickfix.entry()
  @type file_offer :: {pid(), String.t(), BufferProcess.task_review_offer()}
  @type diff_line :: {:added | :removed | :hunk | :note, String.t()}
  @type status :: {Tokens.state_id() | nil, non_neg_integer()} | nil
  @type verification_status :: :passed | :failed | :running | :unknown
  @type verification :: %{
          status: verification_status(),
          label: String.t(),
          summary: String.t() | nil,
          job_id: String.t() | nil,
          job_epoch: pos_integer() | nil,
          output_ref: MingaAgent.Tool.Output.Reference.t() | nil,
          preview: String.t() | nil,
          exit_code: integer() | nil
        }
  @type file_decision ::
          {Path.t(), non_neg_integer(), non_neg_integer(), UndoHistory.review_decision_lines()}
  @type t :: %__MODULE__{
          task: String.t(),
          title: String.t(),
          root: Path.t() | nil,
          status: status(),
          verification: verification() | nil,
          pending: [entry()],
          decisions: [file_decision()],
          unavailable: [String.t()],
          all: [{pid(), BufferProcess.review_target()}],
          selected: key() | nil,
          inline_diff: {key(), [diff_line()]} | nil,
          file_diffs: %{optional(key()) => [diff_line()]},
          file_diff_errors: %{optional(key()) => String.t()},
          diffs_hidden?: boolean(),
          celebrate?: boolean(),
          multiple_agents?: boolean()
        }

  @enforce_keys [:task, :title]
  defstruct [
    :task,
    :title,
    :root,
    :status,
    :verification,
    :selected,
    :inline_diff,
    file_diffs: %{},
    file_diff_errors: %{},
    diffs_hidden?: false,
    pending: [],
    decisions: [],
    unavailable: [],
    all: [],
    celebrate?: false,
    multiple_agents?: false
  ]

  @spec new(String.t(), String.t()) :: t()
  def new(task, title), do: %__MODULE__{task: task, title: title}

  @spec describe(t(), String.t(), Path.t() | nil, status()) :: t()
  def describe(%__MODULE__{} = review, title, root, status),
    do: %{review | title: title, root: root, status: status}

  @doc "Records whether multiple agents currently have reviewable changes."
  @spec with_multiple_agents(t(), boolean()) :: t()
  def with_multiple_agents(%__MODULE__{} = review, multiple?) when is_boolean(multiple?),
    do: %{review | multiple_agents?: multiple?}

  @doc "Records the task's latest verification check or job verdict without conflating it with kept edits."
  @spec with_verification(t(), verification() | nil) :: t()
  def with_verification(%__MODULE__{} = review, verification) do
    celebrate? =
      if match?(%{status: :failed}, verification), do: false, else: review.celebrate?

    %{review | verification: verification, celebrate?: celebrate?}
  end

  @doc "True when the task's latest verification verdict failed."
  @spec verification_failed?(t()) :: boolean()
  def verification_failed?(%__MODULE__{verification: %{status: :failed}}), do: true
  def verification_failed?(%__MODULE__{}), do: false

  @doc "Updates from one set of file observations. A missing history blocks completion, even when there are no offers."
  @spec refresh(t(), [file_offer()], [String.t()]) :: t()
  def refresh(%__MODULE__{} = review, files, unavailable) do
    files = Enum.sort_by(files, &elem(&1, 1))

    pending =
      for {buffer, path, {entries, _, _}} <- files,
          {unit, target, ranges, detail} <- Enum.sort_by(entries, &elem(&1, 2)) do
        {{buffer, unit}, path, first_position(ranges), target, detail}
      end

    all = for {buffer, _, {_, target, _}} <- files, target != nil, do: {buffer, target}

    decisions =
      for {_, path, {_, _, {kept, rejected, lines}}} <- files,
          kept + rejected > 0,
          do: {path, kept, rejected, lines}

    celebrate? =
      pending == [] and unavailable == [] and not verification_failed?(review) and
        decisions != [] and (review.celebrate? or review.pending != [])

    %{
      review
      | pending: pending,
        decisions: decisions,
        all: all,
        unavailable: Enum.sort(unavailable),
        selected: retained_selection(review.selected, pending),
        inline_diff: nil,
        file_diffs: %{},
        file_diff_errors: %{},
        celebrate?: celebrate?
    }
  end

  @doc "Preserves inline previews through refresh only while their displayed offers are unchanged."
  @spec retain_preview(t(), t()) :: t()
  def retain_preview(%__MODULE__{} = review, %__MODULE__{} = prior) do
    review = retain_inline_diff(review, prior)
    retain_file_diffs(review, prior)
  end

  @spec retain_inline_diff(t(), t()) :: t()
  defp retain_inline_diff(review, %__MODULE__{inline_diff: {key, _} = diff} = prior) do
    with {^key, _, _, offer, _} <- selected(prior),
         {^key, _, _, ^offer, _} <- selected(review) do
      %{review | inline_diff: diff}
    else
      _ -> review
    end
  end

  defp retain_inline_diff(review, _prior), do: review

  @spec retain_file_diffs(t(), t()) :: t()
  defp retain_file_diffs(
         review,
         %__MODULE__{file_diffs: prior_diffs, file_diff_errors: prior_errors} = prior
       )
       when map_size(prior_diffs) > 0 or map_size(prior_errors) > 0 do
    prior_offers = Map.new(prior.pending, fn {key, _, _, offer, _} -> {key, offer} end)
    known_keys = MapSet.new(Map.keys(review.file_diffs) ++ Map.keys(review.file_diff_errors))

    retained_diffs =
      retain_matching_entries(
        review.pending,
        review.file_diffs,
        known_keys,
        prior_offers,
        prior_diffs
      )

    retained_errors =
      retain_matching_entries(
        review.pending,
        review.file_diff_errors,
        known_keys,
        prior_offers,
        prior_errors
      )

    %{
      review
      | file_diffs: retained_diffs,
        file_diff_errors: retained_errors,
        diffs_hidden?: prior.diffs_hidden?
    }
  end

  defp retain_file_diffs(review, %__MODULE__{diffs_hidden?: hidden?}),
    do: %{review | diffs_hidden?: hidden?}

  @spec retain_matching_entries(
          [entry()],
          %{optional(key()) => val},
          MapSet.t(key()),
          %{optional(key()) => BufferProcess.review_target()},
          %{optional(key()) => val}
        ) :: %{optional(key()) => val}
        when val: var
  defp retain_matching_entries(pending, current_map, known_keys, prior_offers, prior_map) do
    Enum.reduce(pending, current_map, fn {key, _, _, offer, _}, acc ->
      with false <- MapSet.member?(known_keys, key),
           {:ok, ^offer} <- Map.fetch(prior_offers, key),
           {:ok, value} <- Map.fetch(prior_map, key) do
        Map.put(acc, key, value)
      else
        _ -> acc
      end
    end)
  end

  @spec first_position([{Document.position(), Document.position()}]) :: Document.position() | nil
  defp first_position([{position, _} | _]), do: position
  defp first_position([]), do: nil

  @spec retained_selection(key() | nil, [entry()]) :: key() | nil
  defp retained_selection(_key, []), do: nil

  defp retained_selection(key, [{first, _, _, _, _} | _] = pending) do
    if List.keymember?(pending, key, 0), do: key, else: first
  end

  @spec selected(t()) :: entry() | nil
  def selected(%__MODULE__{pending: pending, selected: key}), do: List.keyfind(pending, key, 0)

  @doc "Returns the selected offer's one-based position in the task's pending review order."
  @spec selected_position(t()) ::
          {pid(), Path.t(), BufferProcess.review_target(), pos_integer(), pos_integer()} | nil
  def selected_position(%__MODULE__{pending: pending, selected: key}) do
    {position, total} =
      Enum.reduce(pending, {nil, 0}, fn
        {{buffer, _} = selected, path, _, target, _}, {_, count} when selected == key ->
          {{buffer, path, target, count + 1}, count + 1}

        _entry, {position, count} ->
          {position, count + 1}
      end)

    case position do
      {buffer, path, target, ordinal} -> {buffer, path, target, ordinal, total}
      nil -> nil
    end
  end

  @doc "Selects an exact offered change, leaving an already-selected preview open."
  @spec select(t(), key() | nil) :: t()
  def select(%__MODULE__{selected: key} = review, key), do: review

  def select(%__MODULE__{} = review, nil),
    do: %{review | selected: nil, inline_diff: nil}

  def select(%__MODULE__{} = review, key) do
    if List.keymember?(review.pending, key, 0),
      do: %{review | selected: key, inline_diff: nil},
      else: review
  end

  @spec navigate(t(), :next | :previous) :: t()
  def navigate(%__MODULE__{pending: []} = review, _), do: review

  def navigate(%__MODULE__{} = review, direction) do
    key = review.selected

    entry =
      case direction do
        :next -> next_entry(review.pending, key, hd(review.pending))
        :previous -> previous_entry(review.pending, key, nil)
      end

    %{review | selected: elem(entry, 0), inline_diff: nil}
  end

  @spec next_entry([entry()], key() | nil, entry()) :: entry()
  defp next_entry([{key, _, _, _, _}, next | _], key, _first), do: next
  defp next_entry([_ | rest], key, first), do: next_entry(rest, key, first)
  defp next_entry([], _key, first), do: first

  @spec previous_entry([entry()], key() | nil, entry() | nil) :: entry()
  defp previous_entry([{key, _, _, _, _} | _], key, previous) when previous != nil, do: previous
  defp previous_entry([entry | rest], key, _previous), do: previous_entry(rest, key, entry)
  defp previous_entry([], _key, previous), do: previous

  @spec show_diff(t(), key(), [diff_line()]) :: t()
  def show_diff(%__MODULE__{selected: key} = review, key, lines),
    do: %{review | inline_diff: {key, lines}, diffs_hidden?: false}

  def show_diff(%__MODULE__{} = review, _superseded, _lines), do: review

  @spec hide_diff(t()) :: t()
  def hide_diff(%__MODULE__{} = review), do: %{review | inline_diff: nil}

  @doc "True when a diff preview has been loaded for `key`."
  @spec has_preview?(t(), key() | nil) :: boolean()
  def has_preview?(%__MODULE__{}, nil), do: false

  def has_preview?(%__MODULE__{file_diffs: file_diffs, inline_diff: inline_diff}, key) do
    Map.has_key?(file_diffs, key) or match?({^key, _lines}, inline_diff)
  end

  @doc "True when every pending change has a verified diff preview and no preview errors exist."
  @spec all_previews_ready?(t()) :: boolean()
  def all_previews_ready?(%__MODULE__{pending: pending, file_diff_errors: errors} = review) do
    pending != [] and map_size(errors) == 0 and
      Enum.all?(pending, fn {key, _, _, _, _} -> has_preview?(review, key) end)
  end

  @doc "Stores preloaded unified diffs for pending entries whose accepted `target` still matches."
  @spec put_file_diffs(t(), %{optional(key()) => {BufferProcess.review_target(), [diff_line()]}}) ::
          t()
  def put_file_diffs(%__MODULE__{} = review, diffs) when is_map(diffs) do
    filtered = filter_matching_targets(review.pending, diffs)
    next_errors = Map.drop(review.file_diff_errors, Map.keys(filtered))

    %{
      review
      | file_diffs: Map.merge(review.file_diffs, filtered),
        file_diff_errors: next_errors
    }
  end

  @doc "Stores preview refusal reasons for pending entries whose accepted `target` still matches."
  @spec put_file_diff_errors(t(), %{
          optional(key()) => {BufferProcess.review_target(), String.t()}
        }) ::
          t()
  def put_file_diff_errors(%__MODULE__{} = review, errors) when is_map(errors) do
    filtered = filter_matching_targets(review.pending, errors)
    next_diffs = Map.drop(review.file_diffs, Map.keys(filtered))

    %{
      review
      | file_diffs: next_diffs,
        file_diff_errors: Map.merge(review.file_diff_errors, filtered)
    }
  end

  @spec filter_matching_targets(
          [entry()],
          %{optional(key()) => {BufferProcess.review_target(), val}}
        ) :: %{optional(key()) => val}
        when val: var
  defp filter_matching_targets(pending, entries) do
    pending_targets = Map.new(pending, fn {key, _, _, target, _} -> {key, target} end)

    Enum.reduce(entries, %{}, fn
      {key, {target, value}}, acc ->
        if Map.fetch(pending_targets, key) == {:ok, target},
          do: Map.put(acc, key, value),
          else: acc

      _, acc ->
        acc
    end)
  end

  @doc "Sets whether Tour inline diffs are collapsed."
  @spec set_diffs_hidden(t(), boolean()) :: t()
  def set_diffs_hidden(%__MODULE__{} = review, hidden?) when is_boolean(hidden?),
    do: %{
      review
      | diffs_hidden?: hidden?,
        inline_diff: if(hidden?, do: nil, else: review.inline_diff)
    }

  @doc "Returns the active 1-based Guided Review Tour file stop `{index, total, path, entries}`."
  @spec active_stop(t()) :: {pos_integer(), pos_integer(), Path.t(), [entry()]} | nil
  def active_stop(%__MODULE__{pending: []}), do: nil

  def active_stop(%__MODULE__{pending: pending, selected: selected}) do
    pending
    |> Enum.chunk_by(&elem(&1, 1))
    |> active_stop_from_stops(selected)
  end

  @doc "Advances selection to the first pending change of the next pending file stop, wrapping around."
  @spec skip_file(t()) :: t()
  def skip_file(%__MODULE__{pending: []} = review), do: review

  def skip_file(%__MODULE__{pending: pending, selected: selected} = review) do
    case Enum.chunk_by(pending, &elem(&1, 1)) do
      [_, _ | _] = stops ->
        {index, total, _path, _entries} = active_stop_from_stops(stops, selected)
        next_index = rem(index, total)
        [{next_key, _, _, _, _} | _] = Enum.at(stops, next_index)
        %{review | selected: next_key, inline_diff: nil}

      _single ->
        review
    end
  end

  @spec active_stop_from_stops([[entry()]], key() | nil) ::
          {pos_integer(), pos_integer(), Path.t(), [entry()]}
  defp active_stop_from_stops(stops, selected) do
    total = length(stops)

    {stop_entries, index} =
      stops
      |> Enum.with_index(1)
      |> Enum.find(fn {entries, _idx} ->
        Enum.any?(entries, fn {key, _, _, _, _} -> key == selected end)
      end)
      |> Kernel.||({hd(stops), 1})

    [{_, path, _, _, _} | _] = stop_entries
    {index, total, path, stop_entries}
  end

  @doc "The shared locations projection includes only unreviewed changes, in tree order."
  @spec locations(t()) :: [location()]
  def locations(%__MODULE__{pending: pending}) do
    for {{buffer, unit}, path, position, target, _} <- pending, position != nil do
      {path, position, {:review_unit, buffer, unit, target}}
    end
  end
end
