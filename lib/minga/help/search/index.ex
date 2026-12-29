defmodule Minga.Help.Search.Index do
  @moduledoc "Precomputed search fields for the installed Help reference."

  alias Minga.Help.Reference

  @typep terms :: MapSet.t(String.t())

  @type document :: %{
          entry: Reference.entry(),
          symbols: [[String.t()]],
          name: terms(),
          phrases: [[String.t()]],
          intent: terms(),
          heading: terms(),
          summary: terms(),
          body: terms()
        }

  @filler MapSet.new(~w(
    a about actually already also am an and any are as at be been before being but by can
    config could current currently did do does doing down each even extension for from get give got had has have
    havent having her here hey him his how i if im in including into is it its ive just know let
    like me minga might my need no of on one onto or our out please really relaunch restart restarting right said same say see session
    should so some something still than that the their them then there these they thing this
    those through to too up us use useful using want was we were what whats when whenever
    where whether which while who why will with within without would yet you your
  ))

  # Fold common wording differences across the query and the reference alike.
  @variants [
              bind: ~w(assign binding bindings keybind keybinding keybindings),
              buffer: ~w(document documents),
              choose: ~w(chooses choosing pick picked picking select selecting selection selects),
              choice: ~w(choices chooser menu menus picker),
              column: ~w(columns),
              command: ~w(action actions cmd commands),
              config: ~w(configuration),
              current: ~w(active currently),
              cursor: ~w(caret cursors),
              define:
                ~w(add added adding create creates creating declare declares declaring defines defining expose make making new register registers registering),
              edit: ~w(edits editing),
              extension: ~w(extensions),
              file: ~w(files),
              inspect: ~w(check checks inspects),
              key: ~w(keys shortcut shortcuts),
              line: ~w(lines),
              move: ~w(go jump jumping jumps moves moving navigate),
              number: ~w(numbered numbers),
              open: ~w(opening opens),
              option: ~w(options),
              position: ~w(location locations positioning positions),
              read: ~w(get gets reading reads),
              result: ~w(findings results),
              return: ~w(returning returns),
              run: ~w(activate execute executes invoke running runs),
              show: ~w(display offer offers present presents shows),
              text: ~w(contents content),
              write: ~w(writes writing written)
            ]
            |> Enum.flat_map(fn {term, variants} ->
              Enum.map(variants, &{&1, Atom.to_string(term)})
            end)
            |> Map.new()

  @doc "Builds the immutable index from the validated supported entries."
  @spec build([Reference.entry()]) :: [document()]
  def build(entries), do: Enum.map(entries, &document/1)

  @doc "Indexes only the approved public name and description of a live command."
  @spec command(String.t(), String.t()) :: document()
  def command(name, description) do
    %{
      entry: %{"id" => "command:" <> name, "context" => "live_command"},
      symbols: [words(name)],
      name: term_set([name]),
      phrases: [normalize(name), normalize(description)],
      intent: MapSet.new(),
      heading: MapSet.new(),
      summary: term_set([description]),
      body: MapSet.new()
    }
  end

  @doc "Splits text at case changes and punctuation, retaining whole lowercase words."
  @spec words(String.t()) :: [String.t()]
  def words(text) do
    text
    |> String.replace(~r/(\p{Lu})(\p{Lu}\p{Ll})/u, "\\1 \\2")
    |> String.replace(~r/([\p{Ll}\p{N}])(\p{Lu})/u, "\\1 \\2")
    |> String.replace(~r/['’]/u, "")
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
  end

  @doc "Normalizes meaningful task words in their original order."
  @spec terms([String.t()]) :: [String.t()]
  def terms(words) do
    words
    |> Enum.map(&Map.get(@variants, &1, &1))
    |> Enum.reject(&MapSet.member?(@filler, &1))
    |> Enum.uniq()
  end

  @spec document(Reference.entry()) :: document()
  defp document(entry) do
    callables = [entry["id"] | entry["aliases"]]
    names = Enum.map(callables, &callable_name/1)
    shorthand = Map.get(entry, "search_shorthand", [])
    phrases = Enum.map(entry["search_phrases"], &normalize/1)
    {headings, prose} = markdown_fields(entry["markdown"])

    %{
      entry: entry,
      symbols: Enum.map(callables ++ shorthand, &words/1),
      name: term_set(names),
      phrases: phrases ++ Enum.map(shorthand, &normalize/1),
      intent: term_set(entry["search_phrases"] ++ shorthand),
      heading: term_set(headings),
      summary: term_set([entry["summary"]]),
      body: term_set(prose)
    }
  end

  @spec callable_name(String.t()) :: String.t()
  defp callable_name(callable) do
    callable |> String.split(".") |> Enum.at(-1) |> String.replace(~r/\/\d+\z/, "")
  end

  @spec markdown_fields(String.t()) :: {[String.t()], [String.t()]}
  defp markdown_fields(markdown) do
    markdown
    |> String.replace(~r/^```[^\n]*\n.*?^```[^\n]*$/ms, "")
    |> String.split("\n", trim: true)
    |> Enum.split_with(&String.starts_with?(&1, "#"))
  end

  @spec normalize(String.t()) :: [String.t()]
  defp normalize(text), do: text |> words() |> terms()

  @spec term_set([String.t()]) :: terms()
  defp term_set(texts), do: texts |> Enum.flat_map(&normalize/1) |> MapSet.new()
end
