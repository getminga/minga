defmodule Minga.Test.ProjectSearchStub do
  @moduledoc """
  Test stand-in for `Minga.Project.ProjectSearch`, configured in `config/test.exs`.

  A root registered with `set_results/2` answers from memory, so a storyboard session never spawns ripgrep while tests run concurrently. Any other root runs the real search, so the search's own tests keep their behaviour.
  """

  alias Minga.Project.ProjectSearch
  alias Minga.Project.Root

  @table __MODULE__

  @doc "Creates the ETS table. Call once from test_helper.exs."
  @spec ensure_table() :: :ok
  def ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  end

  @doc "Answers every search under `root` from memory with the given matches, coverage and completed scan count."
  @spec set_results(
          String.t(),
          [ProjectSearch.match()],
          ProjectSearch.coverage(),
          ProjectSearch.searched_files()
        ) :: :ok
  def set_results(root, matches, coverage \\ :visible, searched_files \\ nil)
      when is_binary(root) and is_list(matches) do
    {:ok, path} = Root.canonical_path(root)
    :ets.insert(@table, {path, matches, coverage, searched_files})
    :ok
  end

  @doc "Answers particular queries differently, using the default response for other queries."
  @spec set_query_results(
          String.t(),
          %{
            (String.t() | :default) =>
              {[ProjectSearch.match()], ProjectSearch.coverage(), ProjectSearch.searched_files()}
          }
        ) :: :ok
  def set_query_results(root, results) do
    {:ok, path} = Root.canonical_path(root)
    :ets.insert(@table, {path, results})
    :ok
  end

  @doc "Searches like `Minga.Project.ProjectSearch.search/2`, from memory for a registered root."
  @spec search(String.t(), Root.t()) :: ProjectSearch.result()
  def search(query, %Root{path: path} = root) do
    case :ets.lookup(@table, path) do
      [{_root, matches, coverage, searched_files}] ->
        if query == "",
          do: {:error, "Empty search query"},
          else: {:ok, matches, false, coverage, searched_files}

      [{_root, results}] ->
        {matches, coverage, searched_files} =
          Map.get(results, query, Map.fetch!(results, :default))

        {:ok, matches, false, coverage, searched_files}

      [] ->
        ProjectSearch.search(query, root)
    end
  end
end
