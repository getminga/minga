defmodule Minga.Help.Lookup do
  @moduledoc "Bounded lookup of the installed reference and explicitly permitted editor facts."

  alias Minga.Help.Docs
  alias Minga.Help.Reference
  alias Minga.Help.Search

  @name "minga_help"
  @description "Search installed Minga Help by task, fully qualified callable name (with or without /arity), or exact module, type, callback or guide ID. Follow More Help IDs verbatim for bounded continuation; use ID#page for the full Markdown, or ID#example for the first named example. Help is read-only. Live command facts require an authorized editor pane; search by effective binding or use command:NAME for one visible command."
  @max_query_bytes 1_024
  @max_result_bytes 2_048
  @advice_id "Minga.Config.advise/3"
  @availability " Current availability is unverified."
  @more_help "\n\nMore Help: "
  @omitted_commands "\nSome command facts exceed the lookup limit."

  @type host_role :: :host | :worker
  @type command_fact :: %{
          id: String.t(),
          name: String.t(),
          description: String.t(),
          origin: String.t(),
          scope: String.t(),
          keys: [String.t()] | :unknown,
          dispatch: String.t()
        }
  @type command_query :: :static | :all | {:name, String.t()}
  @type unavailable_reason :: :no_subject | :unverified | :reload_in_progress | :partial_config
  @type command_selection :: :all | {:name, String.t()}
  @type command_context ::
          (command_selection() -> {:ok, [command_fact()]} | {:error, unavailable_reason()})
  @typep section :: {String.t(), String.t()}
  @type arguments :: %{required(String.t()) => String.t()}
  @type answer :: %{
          required(String.t()) => String.t()
        }

  @doc "Returns the reserved lookup name."
  @spec name() :: String.t()
  def name, do: @name

  @doc "Returns the shared tool descriptor in the MCP shape."
  @spec descriptor() :: map()
  def descriptor do
    %{
      "name" => @name,
      "description" => @description,
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"query" => %{"type" => "string", "maxLength" => @max_query_bytes}},
        "required" => ["query"],
        "additionalProperties" => false
      }
    }
  end

  @doc "Accepts one short UTF-8 query."
  @spec validate(term()) :: {:ok, arguments()} | {:error, :invalid_arguments}
  def validate(%{"query" => query} = arguments)
      when map_size(arguments) == 1 and is_binary(query) and byte_size(query) <= @max_query_bytes do
    if String.valid?(query),
      do: {:ok, %{"query" => Search.normalize_query(query)}},
      else: {:error, :invalid_arguments}
  end

  def validate(_arguments), do: {:error, :invalid_arguments}

  @doc """
  Answers from the executing installation. The optional command context reads inert facts for
  a pane already authorized by the caller; static lookups never call it.
  """
  @spec call(term(), host_role(), command_context() | nil) ::
          {:ok, answer()} | {:error, :invalid_arguments}
  def call(arguments, role, context \\ nil) when role in [:host, :worker] do
    with {:ok, %{"query" => query}} <- validate(arguments),
         {:ok, static} <- resolve(arguments, role, &Reference.load/0) do
      {:ok, contextual_answer(static, query, context)}
    end
  end

  @spec contextual_answer(answer(), String.t(), command_context() | nil) :: answer()
  defp contextual_answer(static, query, nil), do: without_commands(static, query, :no_subject)

  defp contextual_answer(static, query, read) do
    case command_query(query) do
      :static ->
        static

      selection ->
        case read.(selection) do
          {:ok, facts} -> with_commands(static, query, facts)
          {:error, reason} -> without_commands(static, query, reason)
        end
    end
  end

  @doc "Keeps canonical API IDs on the static Help path."
  @spec command_query(String.t()) :: command_query()
  def command_query("command:" <> name), do: {:name, name}

  def command_query(query) do
    if Search.qualified_name?(query) or not is_nil(Search.section_query(query)),
      do: :static,
      else: :all
  end

  @doc "Adds the current permitted command facts to a bounded Help answer."
  @spec with_commands(answer(), String.t(), [command_fact()]) :: answer()
  def with_commands(static, query, facts) do
    case command_query(query) do
      {:name, _name} ->
        live_answer(static, "Current editor command:", facts, "entry")

      :all ->
        live_answer(
          static,
          "Current editor commands:",
          Search.command_matches(facts, query, 3),
          "matches"
        )
    end
  end

  @spec live_answer(answer(), String.t(), [command_fact()], String.t()) :: answer()
  defp live_answer(static, _heading, [], "entry") do
    reason = "No command is visible with that registered name."
    {_header, body} = split_answer(static)
    reason = if static["status"] == "unavailable", do: reason <> "\n" <> body, else: reason
    result("not_found", live_header(static), reason)
  end

  defp live_answer(static, _heading, [], _status), do: append_verified_miss(static)

  defp live_answer(static, heading, hits, status) do
    {_header, body} = split_answer(static)

    guidance =
      "\n\n" <>
        command_customization() <>
        "\nDispatch eligibility does not grant permission to execute a command."

    guidance =
      if static["status"] == "unavailable",
        do: guidance <> "\n" <> body,
        else: guidance

    prefix = live_header(static) <> "\n\n"

    prefix =
      if status == "matches" and static["status"] not in ["unavailable", "not_found"],
        do: prefix <> body <> "\n\n" <> heading,
        else: prefix <> heading

    # A large command section must not displace the installed answer to the task.
    if byte_size(prefix) + byte_size(guidance) + byte_size(@omitted_commands) <= @max_result_bytes do
      status = if static["status"] == "unsupported", do: "unsupported", else: status
      %{"status" => status, "text" => append_commands(prefix, hits, guidance)}
    else
      static
    end
  end

  @doc "Points from a registered command to the installed customization contract."
  @spec command_customization() :: String.t()
  def command_customization do
    "Customize a registered command by name in trusted config: see `#{@advice_id}`. " <>
      "This inspection does not verify existing advice or overrides."
  end

  @doc "Keeps installed Help available when the current editor could not be inspected."
  @spec without_commands(answer(), String.t(), unavailable_reason()) :: answer()
  def without_commands(static, query, reason) do
    {header, body} = split_answer(static)
    explanation = command_unavailable(reason)
    text = header <> " " <> explanation

    case command_query(query) do
      {:name, _name} ->
        documentation =
          if static["status"] == "unavailable",
            do: body,
            else: "For the installed command customization contract, look up `#{@advice_id}`."

        result("unavailable", text, documentation)

      _ ->
        if byte_size(text <> "\n\n" <> body) <= @max_result_bytes,
          do: %{static | "text" => text <> "\n\n" <> body},
          else: static
    end
  end

  @spec append_verified_miss(answer()) :: answer()
  defp append_verified_miss(static) do
    {_header, body} = split_answer(static)
    text = live_header(static) <> "\n\nNo visible current editor command matches.\n\n" <> body
    if byte_size(text) <= @max_result_bytes, do: %{static | "text" => text}, else: static
  end

  @spec command_unavailable(unavailable_reason()) :: String.t()
  defp command_unavailable(:no_subject), do: "No attached editor pane is available to inspect."
  defp command_unavailable(:unverified), do: "Current command facts could not be verified."

  defp command_unavailable(:reload_in_progress),
    do: "Current command facts could not be verified while configuration is reloading."

  defp command_unavailable(:partial_config),
    do: "Current command facts could not be verified after a configuration load failed."

  @spec append_commands(String.t(), [command_fact()], String.t()) :: String.t()
  defp append_commands(text, commands, guidance) do
    limit = @max_result_bytes - byte_size(guidance) - byte_size(@omitted_commands)

    Enum.reduce_while(commands, text, fn command, acc ->
      row = format_command(command)

      if byte_size(acc) + 1 + byte_size(row) <= limit,
        do: {:cont, acc <> "\n" <> row},
        else: {:halt, acc <> @omitted_commands}
    end) <> guidance
  end

  @spec format_command(command_fact()) :: String.t()
  defp format_command(fact) do
    keys =
      case fact.keys do
        :unknown -> "could not be verified in this context"
        [] -> "unbound"
        keys -> format_keys(keys)
      end

    "- #{quote_field(fact.id)} (#{quote_field(fact.origin)}): #{quote_field(fact.description)}. Scope: #{quote_field(fact.scope)}. Effective keys: #{keys}. Dispatch: #{quote_field(fact.dispatch)}."
  end

  @spec format_keys([String.t()]) :: String.t()
  defp format_keys(keys) do
    visible = keys |> Enum.filter(&(byte_size(&1) <= 56)) |> Enum.take(8)
    text = Enum.map_join(visible, ", ", &quote_field/1)

    cond do
      visible == keys -> text
      visible == [] -> "the configured sequence exceeds the lookup limit"
      true -> text <> " (more bindings omitted)"
    end
  end

  @spec quote_field(String.t()) :: String.t()
  defp quote_field(field), do: JSON.encode!(shorten(field, 160))

  @spec split_answer(answer()) :: {String.t(), String.t()}
  defp split_answer(%{"text" => text}) do
    case String.split(text, "\n\n", parts: 2) do
      [header, body] -> {header, body}
      [header] -> {header, ""}
    end
  end

  @spec live_header(answer()) :: String.t()
  defp live_header(answer) do
    {header, _body} = split_answer(answer)
    String.replace_suffix(header, @availability, "")
  end

  @doc false
  @spec resolve(term(), host_role(), (-> {:ok, Reference.t()} | {:error, :reference_unavailable})) ::
          {:ok, answer()} | {:error, :invalid_arguments}
  def resolve(arguments, role, load) do
    with {:ok, %{"query" => query}} <- validate(arguments) do
      case load.() do
        {:ok, reference} ->
          {:ok, answer(reference, query, header(role, Reference.build(reference)))}

        {:error, :reference_unavailable} ->
          build = :minga |> Application.spec(:vsn) |> to_string()
          {:ok, result("unavailable", header(role, build), "Installed Help is unavailable.")}
      end
    end
  end

  @spec header(host_role(), String.t()) :: String.t()
  defp header(role, build) do
    host = if role == :worker, do: "Remote worker", else: "Minga host"
    "#{host}, build #{build}." <> @availability
  end

  @spec answer(Reference.t(), String.t(), String.t()) :: answer()
  defp answer(_reference, "command:" <> _name, header),
    do: result("not_found", header, "A command identity requires live editor context.")

  defp answer(reference, query, header) do
    case Search.section_query(query) do
      {id, section, offset} -> section_answer(reference, id, section, offset, header)
      nil -> search_answer(Search.query(reference, query, 3), query, header)
    end
  end

  @spec search_answer(Search.result(), String.t(), String.t()) :: answer()
  defp search_answer({:entry, entry}, _query, header) do
    initial = entry_heading(entry)
    result("entry", header, fit_sections(initial, entry["id"], initial_sections(entry), header))
  end

  defp search_answer({:matches, entries}, _query, header) do
    body =
      Enum.reduce_while(entries, "Installed Help matches:", fn entry, body ->
        prereq = if entry["prerequisite"], do: " " <> entry["prerequisite"] <> ".", else: ""

        row =
          "\n- #{entry["id"]} (#{support(entry)}): " <> shorten(entry["summary"], 220) <> prereq

        if byte_size(body) + byte_size(row) <= body_limit(header),
          do: {:cont, body <> row},
          else: {:halt, body}
      end)

    result("matches", header, body)
  end

  defp search_answer({:unsupported, reason}, _query, header),
    do: result("unsupported", header, reason)

  defp search_answer({:error, :reference_unavailable}, _query, header),
    do: result("unavailable", header, "Installed Help is unavailable.")

  defp search_answer(:not_found, query, header) do
    reason =
      if Search.qualified_name?(query),
        do: "No public entry with that identity in installed Help.",
        else: "No relevant entry in installed Help."

    result("not_found", header, reason)
  end

  @spec section_answer(Reference.t(), String.t(), String.t(), non_neg_integer(), String.t()) ::
          answer()
  defp section_answer(reference, id, key, offset, header) do
    case Reference.lookup(reference, id) do
      {:ok, entry} ->
        reply_section(entry, key, offset, header)

      :not_found ->
        search_answer(:not_found, id, header)

      {:error, :reference_unavailable} = error ->
        search_answer(error, id, header)
    end
  end

  @spec reply_section(Reference.entry(), String.t(), non_neg_integer(), String.t()) :: answer()
  defp reply_section(entry, key, offset, header) do
    case section(entry, key) do
      text when is_binary(text) and offset < byte_size(text) ->
        if utf8_boundary(text, offset) == offset,
          do: section_chunk(header, entry, key, text, offset),
          else: missing_section(header)

      _missing ->
        missing_section(header)
    end
  end

  @spec missing_section(String.t()) :: answer()
  defp missing_section(header),
    do: result("not_found", header, "No such section or continuation in this Help entry.")

  @spec section_chunk(
          String.t(),
          Reference.entry(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) :: answer()
  defp section_chunk(header, entry, key, text, offset) do
    prefix = entry_heading(entry) <> "\n\n"
    limit = body_limit(header) - byte_size(prefix)
    size = byte_size(text)

    if size - offset <= limit do
      result("entry", header, prefix <> binary_part(text, offset, size - offset))
    else
      link = entry["id"] <> "#" <> key <> "/"
      reserve = byte_size(@more_help) + byte_size(link) + byte_size(Integer.to_string(size))
      next = utf8_boundary(text, offset + limit - reserve)

      cursor = link <> Integer.to_string(next)
      chunk = prefix <> binary_part(text, offset, next - offset) <> @more_help <> cursor
      Map.put(result("entry", header, chunk), "next", cursor)
    end
  end

  @spec entry_heading(Reference.entry()) :: String.t()
  defp entry_heading(entry) do
    sources = Enum.join(entry["sources"], ", ")

    missing =
      if entry["documentation"] == "missing", do: "Documentation is missing for this entry."

    [
      entry["id"],
      "Context: #{support(entry)}. Origin: #{entry["origin"]}. Sources: #{sources}.",
      entry["prerequisite"],
      missing
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  @spec support(Reference.entry()) :: String.t()
  defp support(%{"context" => "reference"}), do: "reference only; not a supported API"
  defp support(entry), do: entry["context"]

  @spec initial_sections(Reference.entry()) :: [section()]
  defp initial_sections(%{"kind" => "guide", "markdown" => markdown}), do: [{"page", markdown}]

  defp initial_sections(entry) do
    for key <- ["signature", "example", "usage", "types", "examples"],
        text = section(entry, key),
        text != nil,
        do: {key, text}
  end

  @spec section(Reference.entry(), String.t()) :: String.t() | nil
  defp section(%{"signature" => [_ | _] = signatures}, "signature"),
    do: "Signature: " <> Enum.join(signatures, ", ")

  defp section(%{"spec" => [_ | _] = specs}, "types"),
    do: "Types\n```elixir\n" <> Enum.join(specs, "\n") <> "\n```"

  defp section(%{"markdown" => markdown}, "page") when markdown != "", do: markdown

  defp section(%{"markdown" => markdown, "examples" => examples}, "usage") when markdown != "",
    do: "Usage\n" <> String.trim(without_named_examples(markdown, examples))

  defp section(%{"examples" => examples}, "example") when map_size(examples) > 0 do
    {_name, source} = Enum.min(examples)
    fenced_example(source)
  end

  defp section(%{"examples" => examples}, "example-" <> name) do
    case Map.fetch(examples, name) do
      {:ok, source} -> fenced_example(source)
      :error -> nil
    end
  end

  defp section(%{"id" => id, "examples" => examples}, "examples") when map_size(examples) > 1 do
    "Examples\n" <>
      (examples |> Map.keys() |> Enum.sort() |> Enum.map_join("\n", &(id <> "#example-" <> &1)))
  end

  defp section(%{"markdown" => markdown}, key) do
    case Docs.heading(markdown, key) do
      {_line, text} -> text
      nil -> nil
    end
  end

  @spec without_named_examples(String.t(), %{String.t() => String.t()}) :: String.t()
  defp without_named_examples(markdown, examples) when map_size(examples) == 0, do: markdown

  defp without_named_examples(markdown, examples) do
    sources = examples |> Map.values() |> MapSet.new()

    Regex.replace(~r/^## [^\n]+\n\s*```elixir\n(.*?)^```\n?/ms, markdown, fn block, source ->
      if MapSet.member?(sources, source), do: "", else: block
    end)
  end

  @spec fenced_example(String.t()) :: String.t()
  defp fenced_example(source),
    do: "Example\n```elixir\n" <> String.trim_trailing(source) <> "\n```"

  @spec fit_sections(String.t(), String.t(), [section()], String.t()) :: String.t()
  defp fit_sections(initial, id, sections, header) do
    limit = body_limit(header)

    size =
      Enum.reduce(sections, byte_size(initial), fn {_, text}, acc -> acc + 2 + byte_size(text) end)

    if size <= limit do
      Enum.reduce(sections, initial, fn {_, text}, acc -> acc <> "\n\n" <> text end)
    else
      keys = Enum.map(sections, &elem(&1, 0))

      {text, omitted} =
        Enum.reduce(sections, {initial, keys}, &append_section(&1, &2, id, limit))

      text <> section_links(id, omitted)
    end
  end

  @spec append_section(section(), {String.t(), [String.t()]}, String.t(), non_neg_integer()) ::
          {String.t(), [String.t()]}
  defp append_section({key, section}, {text, keys}, id, limit) do
    remaining = List.delete(keys, key)
    reserved = byte_size(section_links(id, remaining))

    if byte_size(text) + 2 + byte_size(section) + reserved <= limit,
      do: {text <> "\n\n" <> section, remaining},
      else: {text, keys}
  end

  @spec section_links(String.t(), [String.t()]) :: String.t()
  defp section_links(_id, []), do: ""
  defp section_links(id, keys), do: @more_help <> Enum.map_join(keys, ", ", &(id <> "#" <> &1))

  @spec body_limit(String.t()) :: non_neg_integer()
  defp body_limit(header), do: @max_result_bytes - byte_size(header) - 2

  @spec shorten(String.t(), pos_integer()) :: String.t()
  defp shorten(text, limit) when byte_size(text) <= limit, do: text

  defp shorten(text, limit),
    do: binary_part(text, 0, utf8_boundary(text, limit - 3)) <> "…"

  @spec utf8_boundary(String.t(), non_neg_integer()) :: non_neg_integer()
  defp utf8_boundary(_text, 0), do: 0

  defp utf8_boundary(text, offset) do
    byte = :binary.at(text, offset)
    if byte in 128..191, do: utf8_boundary(text, offset - 1), else: offset
  end

  @spec result(String.t(), String.t(), String.t()) :: answer()
  defp result(status, header, text), do: %{"status" => status, "text" => header <> "\n\n" <> text}
end
