defmodule Minga.Help.Search do
  @moduledoc """
  Exact and task-based retrieval over the installed Help reference.

  Search uses only the indexes built when the reference loads. Canonical IDs
  and aliases win over qualified callable names and task matches.
  """

  alias Minga.Help.Reference
  alias Minga.Help.Search.Index

  @type identity_result ::
          {:entry, Reference.entry()}
          | {:matches, [Reference.entry()]}
          | {:error, :reference_unavailable}
          | :not_found
  @type result :: identity_result() | {:unsupported, String.t()}

  @typep context :: :either | :config | :extension
  @typep query_terms :: %{
           ordered: [String.t()],
           terms: MapSet.t(String.t()),
           fragments: [String.t()],
           minimum: pos_integer(),
           context: context()
         }
  @typep rank ::
           {integer(), integer(), integer(), integer(), integer(), integer(), integer(),
            integer(), String.t()}

  @unsupported "Config command findings can point to locations in the one buffer the command read."
  @extension_entry "Minga.Config.extension/2"
  @inline_reply_unsupported "This build does not support injecting images, graphs, or interactive widgets into a specific assistant reply; restarting Minga will not add that hook. You can still build a separate local extension without a Minga source checkout using `Minga.Extension.Panel`, `MingaEditor.Extension.Sidebar`, `MingaEditor.Extension.VirtualBuffer`, or `MingaEditor.Extension.Picker`. Look up `Minga.Config.extension/2` for a minimal local extension starter. Authoring source in scratch does not activate it, activating new or changed extension code requires restarting Minga rather than reloading config (ADR-0003), and Help is read-only and grants no permission to install or execute code."

  @doc """
  Finds an exact public entry, all canonical arities of a qualified callable
  name, or the best task matches up to the requested limit.

  A qualified name that misses identity resolution stays a miss. Task queries
  cannot fall through to the general Elixir symbol browser.
  """
  @spec query(Reference.t() | {:error, :reference_unavailable}, String.t(), pos_integer()) ::
          result()
  def query(reference, text, limit) when is_binary(text) and is_integer(limit) and limit > 0 do
    text = String.trim(text)

    case resolve_identity(reference, text) do
      :not_found -> search_intent(reference, text, limit)
      result -> result
    end
  end

  @doc "Resolves an exact Help ID or the canonical arities of a fully qualified callable."
  @spec identity(Reference.t() | {:error, :reference_unavailable}, String.t()) ::
          identity_result()
  def identity(reference, text) when is_binary(text),
    do: resolve_identity(reference, String.trim(text))

  @spec resolve_identity(Reference.t() | {:error, :reference_unavailable}, String.t()) ::
          identity_result()
  defp resolve_identity({:error, :reference_unavailable} = error, _text), do: error

  defp resolve_identity(reference, text) do
    case Reference.lookup(reference, text) do
      {:ok, entry} -> {:entry, entry}
      :not_found -> resolve_callables(reference, text)
      {:error, :reference_unavailable} = error -> error
    end
  end

  @spec resolve_callables(Reference.t(), String.t()) :: identity_result()
  defp resolve_callables(reference, text) do
    if String.contains?(text, "/") do
      :not_found
    else
      case Reference.callables_named(reference, text) do
        [] -> :not_found
        [entry] -> {:entry, entry}
        entries -> {:matches, entries}
      end
    end
  end

  @doc "Normalizes query text copied from an installed Markdown link."
  @spec normalize_query(String.t()) :: String.t()
  def normalize_query(query), do: query |> String.trim() |> String.replace_prefix("help:", "")

  @doc "Recognizes an explicit Help link or a canonical section selector in a picker query."
  @spec link_query(String.t()) :: String.t() | nil
  def link_query(query) do
    case String.trim(query) do
      "help:" <> target -> target
      text -> if section_query(text), do: text
    end
  end

  @doc "Parses a normalized canonical ID, section key, and optional byte continuation."
  @spec section_query(String.t()) :: {String.t(), String.t(), non_neg_integer()} | nil
  def section_query(query) do
    with [id, suffix] <- String.split(query, "#", parts: 2),
         [_, key | offset] <- Regex.run(~r/\A([\p{L}\p{N}_-]+)(?:\/([0-9]{1,12}))?\z/u, suffix) do
      if qualified_name?(id), do: {id, key, section_offset(offset)}
    else
      _ -> nil
    end
  end

  @spec section_offset([String.t()]) :: non_neg_integer()
  defp section_offset([]), do: 0
  defp section_offset([offset]), do: String.to_integer(offset)

  @doc "Ranks already permitted command facts by their declared name and description."
  @spec command_matches([fact], String.t(), pos_integer()) :: [fact]
        when fact: %{
               required(:name) => String.t(),
               required(:description) => String.t(),
               optional(:keys) => [String.t()] | :unknown,
               optional(atom()) => term()
             }
  def command_matches(facts, text, limit) do
    text = String.trim(text)

    case Enum.filter(facts, &effective_binding?(&1, text)) do
      [] ->
        words = Index.words(text)

        case task_terms(words, text) do
          [] -> []
          ordered -> rank_commands(facts, query_terms(words, ordered, :either), limit)
        end

      exact ->
        exact |> Enum.sort_by(& &1.name) |> Enum.take(limit)
    end
  end

  @spec effective_binding?(map(), String.t()) :: boolean()
  defp effective_binding?(%{keys: keys}, text) when is_list(keys), do: text in keys
  defp effective_binding?(_fact, _text), do: false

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

  @doc "Recognizes canonical module, callable, callback, type and guide names."
  @spec qualified_name?(String.t()) :: boolean()
  def qualified_name?("guide:" <> name),
    do: Regex.match?(~r/\Aminga(?:_sdk)?\/[^\/\s]+\z/u, name)

  def qualified_name?(<<prefix, ?:, name::binary>>) when prefix in [?c, ?t],
    do: Regex.match?(~r/\A(?:[\p{L}_][\p{L}\p{N}_]*\.)+[\p{L}_][\p{L}\p{N}_!?]*\/\d+\z/u, name)

  def qualified_name?(name) do
    Regex.match?(
      ~r/\A(?:(?:[\p{L}_][\p{L}\p{N}_]*\.)+[\p{L}_][\p{L}\p{N}_!?]*(?:\/\d+)?|[\p{Lu}][\p{L}\p{N}_]*)\z/u,
      name
    )
  end

  @spec search_intent(Reference.t(), String.t(), pos_integer()) :: result()
  defp search_intent(reference, text, limit) do
    if qualified_name?(text), do: :not_found, else: search_task(reference, text, limit)
  end

  @spec search_task(Reference.t(), String.t(), pos_integer()) :: result()
  defp search_task(reference, text, limit) do
    words = Index.words(text)
    context = authoring_context(words)
    terms = task_terms(words, text)

    cond do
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
        query = query_terms(words, terms, context)
        reference |> Reference.search_entries() |> best_entries(query, limit)
    end
  end

  @spec query_terms([String.t()], [String.t()], context()) :: query_terms()
  defp query_terms(words, ordered, context) do
    terms = MapSet.new(ordered)

    %{
      ordered: ordered,
      terms: terms,
      fragments: fragments(words),
      minimum: min(2, MapSet.size(terms)),
      context: context
    }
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
        Enum.uniq(["move", "number" | terms])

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
      {:error, :reference_unavailable} = error -> error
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
    coverage = overlap(document.primary, query.terms)
    heading = overlap(document.heading, query.terms)
    name = overlap(document.name, query.terms)
    context = document.entry["context"]
    enough_evidence? = max(coverage, heading) >= query.minimum
    fragment? = not enough_evidence? and matches_fragment?(document.symbols, query.fragments)

    if enough_evidence? or fragment? or
         (context == "live_command" and name > 0 and command_topic?(document.name, query.terms)) do
      coverage = if fragment?, do: max(coverage, 1), else: coverage
      intent = overlap(document.intent, query.terms)
      summary = overlap(document.summary, query.terms)
      affinity = context_affinity(query.context, context, name)
      phrase = phrase_match(document, query)
      supported = if context == "reference", do: 0, else: 1

      # A supported operation breaks close matches. It cannot drown out a
      # better named reference entry or a guide section devoted to the task.
      {-phrase, -(coverage + supported), -affinity, -name, -intent, -heading, -summary,
       -supported, document.entry["id"]}
    else
      :miss
    end
  end

  # In compound questions a command can be just one part of the task. Match
  # a topic in its actual name, not a generic word such as "command".
  @spec command_topic?(MapSet.t(String.t()), MapSet.t(String.t())) :: boolean()
  defp command_topic?(name, query) do
    Enum.any?(query, &(&1 not in ~w(buffer command editor run) and MapSet.member?(name, &1)))
  end

  @spec phrase_match(Index.document(), query_terms()) :: 0 | 1 | 2
  defp phrase_match(document, %{ordered: ordered, terms: terms}) do
    cond do
      ordered in document.phrases -> 2
      not match?([_, _ | _], ordered) -> 0
      ordered in document.headings or MapSet.equal?(terms, document.summary) -> 1
      true -> 0
    end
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
  defp contains_fragment?([], _fragments), do: false

  defp contains_fragment?([_token | rest] = symbol, fragments) do
    fragment_prefix?(symbol, fragments) or contains_fragment?(rest, fragments)
  end

  @spec fragment_prefix?([String.t()], [String.t()]) :: boolean()
  defp fragment_prefix?(_tokens, []), do: true
  defp fragment_prefix?([], _fragments), do: false

  defp fragment_prefix?([token | tokens], [fragment | fragments]),
    do: String.starts_with?(token, fragment) and fragment_prefix?(tokens, fragments)
end
