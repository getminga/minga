defmodule Minga.Help.Search do
  @moduledoc """
  Exact and task-based retrieval over the installed supported Help reference.

  Search uses only the index built when the reference loads. IDs and callable aliases are resolved verbatim before task matching.
  """

  alias Minga.Help.Reference
  alias Minga.Help.Search.Index

  @type result ::
          {:entry, Reference.entry()}
          | {:matches, [Reference.entry()]}
          | {:unsupported, String.t()}
          | {:error, :reference_unavailable}
          | :not_found

  @typep context :: :either | :config | :extension
  @typep query_terms :: %{
           ordered: [String.t()],
           terms: MapSet.t(String.t()),
           fragments: [String.t()],
           context: context()
         }
  @typep rank ::
           {integer(), integer(), integer(), integer(), integer(), integer(), integer(),
            integer(), String.t()}

  @unsupported "Config command findings can point to locations in the one buffer the command read."
  @extension_entry "Minga.Config.extension/2"
  @inline_reply_unsupported "This build does not support injecting images, graphs, or interactive widgets into a specific assistant reply; restarting Minga will not add that hook. You can still build a separate local extension without a Minga source checkout using `Minga.Extension.Panel`, `MingaEditor.Extension.Sidebar`, `MingaEditor.Extension.VirtualBuffer`, or `MingaEditor.Extension.Picker`. Look up `Minga.Config.extension/2` for a minimal local extension starter. Authoring source in scratch does not activate it, activating new or changed extension code requires restarting Minga rather than reloading config (ADR-0003), and Help is read-only and grants no permission to install or execute code."

  @doc """
  Finds an exact supported operation or the best supported matches up to the requested limit.

  A qualified name that misses exact lookup stays a miss. Task queries cannot fall through to the general Elixir symbol browser.
  """
  @spec query(Reference.t() | {:error, :reference_unavailable}, String.t(), pos_integer()) ::
          result()
  def query({:error, :reference_unavailable} = error, _text, _limit), do: error

  def query(reference, text, limit) when is_binary(text) and is_integer(limit) and limit > 0 do
    text = String.trim(text)

    case Reference.lookup(reference, text) do
      {:ok, entry} -> {:entry, entry}
      :not_found -> search_intent(reference, text, limit)
    end
  end

  @doc "Ranks already permitted command facts by their declared name and description."
  @spec command_matches([fact], String.t(), pos_integer()) :: [fact]
        when fact: %{
               required(:name) => String.t(),
               required(:description) => String.t(),
               optional(atom()) => term()
             }
  def command_matches(facts, text, limit) do
    words = Index.words(text)
    ordered = task_terms(words, text)

    query = %{
      ordered: ordered,
      terms: MapSet.new(ordered),
      fragments: fragments(words),
      context: :either
    }

    if ordered == [], do: [], else: rank_commands(facts, query, limit)
  end

  @spec rank_commands([fact], query_terms(), pos_integer()) :: [fact]
        when fact: %{
               required(:name) => String.t(),
               required(:description) => String.t(),
               optional(atom()) => term()
             }
  defp rank_commands(facts, query, limit) do
    facts
    |> Enum.reduce(:gb_sets.empty(), fn fact, kept ->
      case rank(Index.command(fact.name, fact.description), query) do
        :miss -> kept
        rank -> keep_best(kept, {rank, fact}, limit)
      end
    end)
    |> :gb_sets.to_list()
    |> Enum.map(&elem(&1, 1))
  end

  @doc "Recognizes a qualified operation name with or without its arity."
  @spec qualified_name?(String.t()) :: boolean()
  def qualified_name?(text) do
    Regex.match?(~r/\A(?:[\p{L}_][\p{L}\p{N}_]*\.)+[\p{L}_][\p{L}\p{N}_!?]*(?:\/\d+)?\z/u, text)
  end

  @spec search_intent(Reference.t(), String.t(), pos_integer()) :: result()
  defp search_intent(reference, text, limit) do
    words = Index.words(text)
    context = authoring_context(words)
    terms = task_terms(words, text)

    cond do
      qualified_name?(text) ->
        :not_found

      requests_inline_reply_widget?(words) ->
        {:unsupported, @inline_reply_unsupported}

      extension_authoring_query?(words, terms) ->
        extension_entry(reference)

      terms == [] ->
        :not_found

      context == :config and requests_cross_file_publication?(words) ->
        {:unsupported, @unsupported}

      context == :either and publication_request?(words) and not editor_query?(words) ->
        :not_found

      true ->
        query = %{
          ordered: terms,
          terms: MapSet.new(terms),
          fragments: fragments(words),
          context: context
        }

        reference |> Reference.search_entries() |> best_entries(query, limit)
    end
  end

  @spec task_terms([String.t()], String.t()) :: [String.t()]
  defp task_terms(words, text) do
    terms = Index.terms(words)

    cond do
      Enum.any?(terms, &(&1 in ["command", "run"])) and shortcut?(words, text) ->
        Enum.uniq(["bind", "key" | terms])

      "line" in terms and "send" in terms and "message" not in terms ->
        Enum.map(terms, &if(&1 == "send", do: "move", else: &1))

      destination?(words) and numbered_line?(text) ->
        Enum.uniq(["move" | terms])

      true ->
        terms
    end
  end

  @spec shortcut?([String.t()], String.t()) :: boolean()
  defp shortcut?(words, text) do
    "shortcut" in words or "shortcuts" in words or ("press" in words and "key" in words) or
      Regex.match?(~r/\b(?:ctrl|control|cmd|alt|option|shift|super|meta)[+-][[:alnum:]]/i, text)
  end

  @spec destination?([String.t()]) :: boolean()
  defp destination?(words) do
    "there" in words and Enum.any?(words, &(&1 in ["get", "go", "jump", "move", "navigate"]))
  end

  @spec numbered_line?(String.t()) :: boolean()
  defp numbered_line?(text), do: Regex.match?(~r/\bline\s+\d+\b/i, text)

  @spec authoring_context([String.t()]) :: context()
  defp authoring_context(words) do
    cond do
      Enum.any?(words, &(&1 in ["config", "configuration"])) or same_session?(words) ->
        :config

      Enum.any?(words, &(&1 in ["extension", "extensions"])) ->
        :extension

      true ->
        :either
    end
  end

  @spec same_session?([String.t()]) :: boolean()
  defp same_session?(words) do
    phrases = [
      ["same", "session"],
      ["without", "restart"],
      ["without", "restarting"],
      ["without", "a", "restart"],
      ["no", "restart"],
      ["without", "a", "relaunch"]
    ]

    open_editor? =
      "while" in words and Enum.any?(words, &(&1 in ["minga", "editor"])) and
        Enum.any?(
          [["is", "open"], ["is", "running"], ["stays", "open"]],
          &mentions_phrase?(words, &1)
        )

    open_editor? or Enum.any?(phrases, &mentions_phrase?(words, &1))
  end

  @spec mentions_phrase?([String.t()], [String.t()]) :: boolean()
  defp mentions_phrase?(words, phrase) do
    words |> Enum.chunk_every(length(phrase), 1, :discard) |> Enum.member?(phrase)
  end

  @spec requests_cross_file_publication?([String.t()]) :: boolean()
  defp requests_cross_file_publication?(words) do
    multiple_files? =
      Enum.any?(
        [["across", "files"], ["multiple", "files"], ["other", "files"]],
        &mentions_phrase?(words, &1)
      )

    multiple_files? and publication_request?(words)
  end

  @spec extension_entry(Reference.t()) :: result()
  defp extension_entry(reference) do
    case Reference.lookup(reference, @extension_entry) do
      {:ok, entry} -> {:entry, entry}
      :not_found -> :not_found
    end
  end

  @spec extension_authoring_query?([String.t()], [String.t()]) :: boolean()
  defp extension_authoring_query?(words, terms) do
    mentions_extension? = Enum.any?(words, &(&1 in ["extension", "extensions"]))

    only_extension_topic? =
      Enum.all?(
        terms,
        &(&1 in ~w(author build define first load local minimal path starter write))
      )

    mentions_extension? and only_extension_topic?
  end

  @spec requests_inline_reply_widget?([String.t()]) :: boolean()
  defp requests_inline_reply_widget?(words) do
    rich_content? =
      Enum.any?(
        words,
        &(&1 in ~w(chart charts diagram diagrams graph graphs image images interactive plot plots widget widgets))
      )

    rich_content? and not composer_attachment?(words) and targets_reply_body?(words)
  end

  @spec composer_attachment?([String.t()]) :: boolean()
  defp composer_attachment?(words) do
    Enum.any?(
      words,
      &(&1 in ~w(attach attached attaching drop dropped dropping paste pasted pasting upload uploaded uploading))
    ) and
      not Enum.any?(words, &(&1 in ~w(assistant assistants reply replies response responses)))
  end

  @spec targets_reply_body?([String.t()]) :: boolean()
  defp targets_reply_body?(words) do
    speakers = ~w(assistant assistants agent agents chat)
    nouns = ~w(message messages reply replies response responses transcript)
    prepositions = ~w(in inside into onto to within)
    determiners = ~w(a an each every individual specific that the this)
    relational_to_prefix = ~w(according adjacent close compared due near next relative up)

    targets_reply_body?(
      nil,
      words,
      prepositions,
      determiners,
      relational_to_prefix,
      speakers,
      nouns
    )
  end

  @spec targets_reply_body?(
          String.t() | nil,
          [String.t()],
          [String.t()],
          [String.t()],
          [String.t()],
          [String.t()],
          [String.t()]
        ) :: boolean()
  defp targets_reply_body?(
         prev,
         [prep | rest],
         prepositions,
         determiners,
         prefixes,
         speakers,
         nouns
       ) do
    relational_to? = prep == "to" and prev in prefixes

    if prep in prepositions and not relational_to? and
         reply_phrase?(Enum.drop_while(rest, &(&1 in determiners)), speakers, nouns) do
      true
    else
      targets_reply_body?(prep, rest, prepositions, determiners, prefixes, speakers, nouns)
    end
  end

  defp targets_reply_body?(_prev, [], _prepositions, _determiners, _prefixes, _speakers, _nouns),
    do: false

  @spec reply_phrase?([String.t()], [String.t()], [String.t()]) :: boolean()
  defp reply_phrase?([speaker, noun | _rest], speakers, nouns),
    do: speaker in speakers and noun in nouns

  defp reply_phrase?(_words, _speakers, _nouns), do: false

  @spec publication_request?([String.t()]) :: boolean()
  defp publication_request?(words) do
    results? = Enum.any?(words, &(&1 in ~w(finding findings list locations result results)))
    publish? = Enum.any?(words, &(&1 in ~w(publish publishes publishing navigable jumpable)))
    "quickfix" in words or (results? and publish?)
  end

  @spec editor_query?([String.t()]) :: boolean()
  defp editor_query?(words),
    do: Enum.any?(words, &(&1 in ~w(minga editor command commands quickfix buffer unsaved)))

  @spec fragments([String.t()]) :: [String.t()]
  defp fragments(words) do
    if Enum.count_until(words, 4) <= 3 and Enum.all?(words, &(String.length(&1) in 2..12)),
      do: words,
      else: []
  end

  @spec best_entries([Index.document()], query_terms(), pos_integer()) :: result()
  defp best_entries(documents, query, limit) do
    documents
    |> Enum.reduce(:gb_sets.empty(), fn document, kept ->
      case rank(document, query) do
        :miss -> kept
        rank -> keep_best(kept, {rank, document.entry}, limit)
      end
    end)
    |> :gb_sets.to_list()
    |> case do
      [] -> :not_found
      matches -> {:matches, Enum.map(matches, &elem(&1, 1))}
    end
  end

  @spec keep_best(:gb_sets.set(), {rank(), term()}, pos_integer()) :: :gb_sets.set()
  defp keep_best(kept, match, limit) do
    kept = :gb_sets.add(match, kept)

    if :gb_sets.size(kept) > limit do
      {_worst, kept} = :gb_sets.take_largest(kept)
      kept
    else
      kept
    end
  end

  @spec rank(Index.document(), query_terms()) :: rank() | :miss
  defp rank(%{entry: %{"context" => "extension"}}, %{context: :config}), do: :miss

  defp rank(document, query) do
    name = overlap(document.name, query.terms)
    intent = overlap(document.intent, query.terms)
    heading = overlap(document.heading, query.terms)
    summary = overlap(document.summary, query.terms)
    body = overlap(document.body, query.terms)

    strong_fields = [document.name, document.intent, document.summary]
    coverage = covered_terms(query.terms, strong_fields)
    outside_body = covered_terms(query.terms, [document.heading | strong_fields])
    phrase = if query.ordered in document.phrases, do: 1, else: 0
    affinity = context_affinity(query.context, document.entry["context"], name)
    fragment = if matches_fragment?(document.symbols, query.fragments), do: 1, else: 0

    if outside_body >= min(2, MapSet.size(query.terms)) or fragment == 1 do
      {-phrase, -max(coverage, fragment), -affinity, -name, -intent, -heading, -summary, -body,
       document.entry["id"]}
    else
      :miss
    end
  end

  @spec covered_terms(MapSet.t(String.t()), [MapSet.t(String.t())]) :: non_neg_integer()
  defp covered_terms(terms, fields) do
    Enum.count(terms, fn word -> Enum.any?(fields, &MapSet.member?(&1, word)) end)
  end

  @spec context_affinity(context(), String.t(), non_neg_integer()) :: 0 | 1
  defp context_affinity(:extension, "extension", _name), do: 1
  defp context_affinity(:config, "config", _name), do: 1
  defp context_affinity(:either, "config", name) when name > 0, do: 1
  defp context_affinity(_, _, _), do: 0

  @spec overlap(MapSet.t(String.t()), MapSet.t(String.t())) :: non_neg_integer()
  defp overlap(field, terms), do: Enum.count(terms, &MapSet.member?(field, &1))

  @spec matches_fragment?([[String.t()]], [String.t()]) :: boolean()
  defp matches_fragment?(_symbols, []), do: false

  defp matches_fragment?(symbols, fragments) do
    Enum.any?(symbols, &contains_fragment?(&1, fragments))
  end

  @spec contains_fragment?([String.t()], [String.t()]) :: boolean()
  defp contains_fragment?(symbol, fragments) do
    symbol
    |> Enum.chunk_every(length(fragments), 1, :discard)
    |> Enum.any?(fn tokens ->
      Enum.zip_reduce(tokens, fragments, true, fn token, fragment, matches? ->
        matches? and String.starts_with?(token, fragment)
      end)
    end)
  end
end
