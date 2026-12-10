defmodule MingaEditor.Agent.MentionRanking do
  @moduledoc """
  Orders the files and folders an `@` mention in the conversation composer offers.

  This module is pure: it ranks an `Index` of project paths against the `Signals` the editor gathered when the completion opened (`MingaEditor.Agent.MentionSignals`).

  With only `@` typed, it offers just the files you are likely talking about: open buffers first (the file in front of you, then the most recent), then files this conversation mentioned or edited (most recent first), then files with uncommitted Git changes.

  With a query, it ranks by match tier first (`MingaEditor.UI.Picker.Scorer.match_tier/2`): exact file name, then file name prefix, then fuzzy match on the file name. The full path takes part only when the query contains `/`, so folder names do not flood ordinary queries. Within a tier the order is open buffers, then files this conversation touched, then uncommitted changes, then Find file's frecency, then path. Folders, shown with a trailing `/`, take part only on an exact or prefix match.
  """

  alias MingaEditor.UI.Picker.Scorer

  defmodule Signals do
    @moduledoc """
    Why a file might be the one you mean, gathered from editor state when the completion opens.

    `open` and `touched` are ordered most relevant first. `edited` is the subset of `touched` this conversation changed, `changed` the files with uncommitted Git changes, and `frecency` Find file's scores. All paths are project-relative; a folder may be named with or without its trailing `/`.
    """

    @type path :: String.t()

    @type t :: %__MODULE__{
            open: [path()],
            touched: [path()],
            edited: MapSet.t(path()),
            changed: MapSet.t(path()),
            frecency: %{path() => non_neg_integer()}
          }

    defstruct open: [], touched: [], edited: MapSet.new(), changed: MapSet.new(), frecency: %{}
  end

  defmodule Index do
    @moduledoc """
    Every project file and the folders that hold them, normalized once when the completion opens so each keystroke only does match work.

    A folder's path ends in `/`.
    """

    @typedoc "Kind, path, lowercase name and lowercase path of one completable entry."
    @type entry :: {:file | :folder, String.t(), String.t(), String.t()}

    @type t :: %__MODULE__{entries: [entry()], files: MapSet.t(String.t())}

    @enforce_keys [:entries, :files]
    defstruct [:entries, :files]
  end

  @typedoc "Why a row ranked where it did, shown as a quiet tag on the row."
  @type tag :: :open | :edited | :changed | nil

  @typedoc "The ranked paths, at most `limit`, and how many entries matched in all."
  @type result :: {[String.t()], non_neg_integer()}

  @doc "Builds the index from project-relative file paths, adding every folder that holds one."
  @spec index([String.t()]) :: Index.t()
  def index(paths) when is_list(paths) do
    folders =
      paths
      |> Enum.flat_map(&ancestor_folders/1)
      |> Enum.uniq()
      |> Enum.map(&entry(:folder, &1))

    %Index{entries: Enum.map(paths, &entry(:file, &1)) ++ folders, files: MapSet.new(paths)}
  end

  @doc """
  Ranks the index for `query`, returning at most `limit` paths best first and the total number of matches.

  An empty query offers only files with a signal, in signal order; see the moduledoc.
  """
  @spec rank(Index.t(), Signals.t(), String.t(), pos_integer()) :: result()
  def rank(%Index{files: files}, %Signals{} = signals, "", limit) when limit > 0 do
    likely =
      signals.open
      |> Enum.concat(signals.touched)
      |> Enum.concat(changed_by_frecency(signals))
      |> Enum.uniq()
      |> Enum.filter(&MapSet.member?(files, &1))

    {Enum.take(likely, limit), Enum.count(likely)}
  end

  def rank(%Index{entries: entries}, %Signals{} = signals, query, limit)
      when is_binary(query) and limit > 0 do
    lower = String.downcase(query)
    match = if String.contains?(lower, "/"), do: &path_tier/2, else: &name_tier/2
    groups = group_positions(signals)

    {count, kept} =
      Enum.reduce(entries, {0, :gb_sets.empty()}, fn entry, {count, kept} ->
        case match.(entry, lower) do
          nil -> {count, kept}
          tier -> {count + 1, keep(kept, sort_key(entry, tier, groups, signals), limit)}
        end
      end)

    {kept |> :gb_sets.to_list() |> Enum.map(&elem(&1, 4)), count}
  end

  @doc "Returns the tag a row carries: open beats edited beats an uncommitted change."
  @spec tag(Signals.t(), String.t()) :: tag()
  def tag(%Signals{} = signals, path) do
    cond do
      path in signals.open -> :open
      MapSet.member?(signals.edited, path) -> :edited
      MapSet.member?(signals.changed, path) -> :changed
      true -> nil
    end
  end

  @doc """
  Returns the grapheme indices of a row's `name` that the typed letters matched, for highlighting.

  The name is matched the way the ranker weights it: by the query, or by its last segment once the query names a folder (`lib/ret` highlights `ret`).
  """
  @spec name_matches(String.t(), String.t()) :: [non_neg_integer()]
  def name_matches(name, query) when is_binary(name) and is_binary(query) do
    typed = query |> String.split("/") |> List.last()
    MingaEditor.UI.Picker.match_positions(name, typed)
  end

  @doc "Returns whether a completion path names a folder."
  @spec folder?(String.t()) :: boolean()
  def folder?(path), do: String.ends_with?(path, "/")

  @spec entry(:file | :folder, String.t()) :: Index.entry()
  defp entry(kind, path) do
    name = path |> String.trim_trailing("/") |> Path.basename()
    {kind, path, String.downcase(name), String.downcase(path)}
  end

  @spec ancestor_folders(String.t()) :: [String.t()]
  defp ancestor_folders(path) do
    path
    |> Path.split()
    |> Enum.drop(-1)
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.map(&(&1 <> "/"))
  end

  # A folder ranks only on a strong match: its exact name or a prefix of it.
  @spec name_tier(Index.entry(), String.t()) :: Scorer.match_tier() | nil
  defp name_tier({kind, _path, name, _lower_path}, query),
    do: strong_only(kind, Scorer.match_tier(name, query))

  # A query that names a folder exactly (`lib/` after drilling in) offers what is
  # inside it, not the folder again, so Enter picks a row inside.
  @spec path_tier(Index.entry(), String.t()) :: Scorer.match_tier() | nil
  defp path_tier({:folder, _path, _name, same}, same), do: nil

  defp path_tier({kind, _path, _name, lower_path}, query),
    do: strong_only(kind, Scorer.match_tier(lower_path, query))

  @spec strong_only(:file | :folder, Scorer.match_tier() | nil) :: Scorer.match_tier() | nil
  defp strong_only(:folder, 2), do: nil
  defp strong_only(_kind, tier), do: tier

  # Signal group and position for each signalled path: open buffers, then
  # conversation files, then uncommitted changes. Unsignalled paths sort after.
  @spec group_positions(Signals.t()) :: %{String.t() => {0 | 1 | 2, non_neg_integer()}}
  defp group_positions(signals) do
    [
      {0, signals.open},
      {1, signals.touched},
      {2, MapSet.to_list(signals.changed)}
    ]
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn {group, paths}, acc ->
      paths
      |> Enum.with_index()
      |> Enum.reduce(acc, fn {path, position}, acc ->
        Map.put(acc, signal_key(path), {group, if(group == 2, do: 0, else: position)})
      end)
    end)
  end

  # Signals name a folder with or without its trailing `/` (a typed `@design/boards`
  # or a completed `@design/boards/`); index folders always end in `/`. Both meet here.
  @spec signal_key(String.t()) :: String.t()
  defp signal_key(path), do: String.trim_trailing(path, "/")

  @spec sort_key(Index.entry(), Scorer.match_tier(), map(), Signals.t()) :: tuple()
  defp sort_key({_kind, path, _name, _lower}, tier, groups, signals) do
    {group, position} = Map.get(groups, signal_key(path), {3, 0})
    {tier, group, position, -Map.get(signals.frecency, path, 0), path}
  end

  # Bounded selection: keep the best `limit` keys without sorting every match.
  @spec keep(:gb_sets.set(), tuple(), pos_integer()) :: :gb_sets.set()
  defp keep(kept, key, limit) do
    kept = :gb_sets.add(key, kept)

    if :gb_sets.size(kept) > limit do
      {_worst, rest} = :gb_sets.take_largest(kept)
      rest
    else
      kept
    end
  end

  @spec changed_by_frecency(Signals.t()) :: [String.t()]
  defp changed_by_frecency(signals) do
    Enum.sort_by(signals.changed, &{-Map.get(signals.frecency, &1, 0), &1})
  end
end
