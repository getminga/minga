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
          headings: [[String.t()]],
          heading: terms(),
          summary: terms(),
          primary: terms()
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
              format: ~w(formatted formatter formatting formats),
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
              wrap: ~w(wrapper wrappers wrapping wraps),
              write: ~w(writes writing written)
            ]
            |> Enum.flat_map(fn {term, variants} ->
              Enum.map(variants, &{&1, Atom.to_string(term)})
            end)
            |> Map.new()

  @doc "Builds the immutable index from the validated public entries."
  @spec build([Reference.entry()]) :: [document()]
  def build(entries), do: Enum.map(entries, &document/1)

  @doc "Indexes only the approved public name and description of a live command."
  @spec command(String.t(), String.t()) :: document()
  def command(name, description) do
    name_words = words(name)
    name_terms = terms(name_words)
    description_terms = normalize(description)

    %{
      entry: %{"id" => "command:" <> name, "context" => "live_command"},
      symbols: [name_words],
      name: MapSet.new(name_terms),
      phrases: [name_terms, description_terms],
      intent: MapSet.new(),
      headings: [],
      heading: MapSet.new(),
      summary: MapSet.new(description_terms),
      primary: MapSet.new(name_terms ++ description_terms)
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
    id = entry["id"]
    shorthand = Map.get(entry, "search_shorthand", [])
    phrases = Enum.map(entry["search_phrases"] ++ shorthand, &normalize/1)
    headings = Map.get(entry, "guide_headings", [])
    name = entry |> entry_name() |> normalize() |> MapSet.new()
    intent = phrases |> Enum.concat() |> MapSet.new()
    summary = entry |> summary_terms() |> MapSet.new()

    %{
      entry: entry,
      symbols: Enum.map([id | entry["aliases"]] ++ shorthand, &words/1),
      name: name,
      phrases: phrases,
      intent: intent,
      headings: headings,
      heading: headings |> Enum.concat() |> MapSet.new(),
      summary: summary,
      primary: name |> MapSet.union(intent) |> MapSet.union(summary)
    }
  end

  @spec entry_name(Reference.entry()) :: String.t()
  defp entry_name(%{"kind" => "guide", "title" => title}), do: title

  defp entry_name(%{"id" => id}) do
    id |> String.split(".") |> List.last() |> String.replace(~r/\/\d+\z/, "")
  end

  @spec summary_terms(Reference.entry()) :: [String.t()]
  defp summary_terms(%{"documentation" => "missing"}), do: []
  defp summary_terms(%{"summary" => summary}), do: normalize(summary)

  @doc "Extracts guide headings at build time so loading the index does not read the guide body."
  @spec guide_headings(String.t()) :: [[String.t()]]
  def guide_headings(markdown) do
    prose = String.replace(markdown, ~r/^ {0,3}```[^\n]*\n.*?^ {0,3}```[^\n]*$/ms, "")

    ~r/^ {0,3}[#]{1,6}\h+(.+)$/m
    |> Regex.scan(prose, capture: :all_but_first)
    |> Enum.map(fn [heading] -> normalize(heading) end)
  end

  @spec normalize(String.t()) :: [String.t()]
  defp normalize(text), do: text |> words() |> terms()
end
