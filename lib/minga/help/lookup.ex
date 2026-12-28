defmodule Minga.Help.Lookup do
  @moduledoc "The shared, bounded lookup of supported operations in installed Minga Help."

  alias Minga.Help.Reference
  alias Minga.Help.Search

  @name "minga_help"
  @description "Find supported Minga operations and examples by task or exact ID. When Help reports an unsupported step, show the supported part and end the search."
  @max_query_bytes 1_024
  @max_result_bytes 2_048

  @type host_role :: :host | :worker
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
      do: {:ok, %{"query" => String.trim(query)}},
      else: {:error, :invalid_arguments}
  end

  def validate(_arguments), do: {:error, :invalid_arguments}

  @doc "Answers using the current host's installed reference."
  @spec call(term(), host_role()) :: {:ok, answer()} | {:error, :invalid_arguments}
  def call(arguments, role) when role in [:host, :worker] do
    resolve(arguments, role, &Reference.load/0)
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
    "#{host}, build #{build}. Current availability is unverified."
  end

  @spec answer(Reference.t(), String.t(), String.t()) :: answer()
  defp answer(reference, query, header) do
    case section_query(query) do
      {id, section} -> section_answer(reference, id, section, header)
      nil -> search_answer(Search.query(reference, query, 3), header)
    end
  end

  @spec section_query(String.t()) :: {String.t(), String.t()} | nil
  defp section_query(query) do
    case String.split(query, "#", parts: 2) do
      [id, section] ->
        if Search.qualified_name?(id) and Regex.match?(~r/\A[\p{L}\p{N}_-]+\z/u, section),
          do: {id, section}

      [_query] ->
        nil
    end
  end

  @spec search_answer(Search.result(), String.t()) :: answer()
  defp search_answer({:entry, entry}, header) do
    summary = header <> "\n\n" <> entry_heading(entry)
    sections = sections(entry)
    all = Enum.map_join(sections, "", fn {_key, text} -> "\n\n" <> text end)

    text =
      if byte_size(summary) + byte_size(all) <= @max_result_bytes do
        summary <> all
      else
        fit_sections(summary, entry["id"], sections)
      end

    bounded_entry(text, header)
  end

  defp search_answer({:matches, entries}, header) do
    hits =
      Enum.map(entries, fn entry ->
        text = "- #{entry["id"]} (#{entry["context"]}): #{entry["summary"]}"

        if entry["prerequisite"], do: text <> " " <> entry["prerequisite"] <> ".", else: text
      end)

    text =
      Enum.reduce_while(hits, header <> "\n\nSupported operations:", fn hit, text ->
        candidate = text <> "\n" <> hit
        if byte_size(candidate) <= @max_result_bytes, do: {:cont, candidate}, else: {:halt, text}
      end)

    %{"status" => "matches", "text" => text}
  end

  defp search_answer({:unsupported, reason}, header), do: result("unsupported", header, reason)

  defp search_answer(:not_found, header),
    do: result("not_found", header, "No relevant supported operation in installed Help.")

  @spec section_answer(Reference.t(), String.t(), String.t(), String.t()) :: answer()
  defp section_answer(reference, id, key, header) do
    with {:ok, entry} <- Reference.lookup(reference, id),
         {^key, section} <- List.keyfind(sections(entry), key, 0) do
      bounded_entry(header <> "\n\n" <> entry_heading(entry) <> "\n\n" <> section, header)
    else
      _missing -> search_answer(:not_found, header)
    end
  end

  @spec bounded_entry(String.t(), String.t()) :: answer()
  defp bounded_entry(text, _header) when byte_size(text) <= @max_result_bytes,
    do: %{"status" => "entry", "text" => text}

  defp bounded_entry(_text, header),
    do:
      result("section_too_large", header, "This installed Help section exceeds the lookup limit.")

  @spec entry_heading(Reference.entry()) :: String.t()
  defp entry_heading(entry) do
    lines = [
      entry["id"],
      "Signature: #{Enum.join(entry["signature"], ", ")}",
      "Context: #{entry["context"]}. Origin: #{entry["origin"]}.",
      entry["prerequisite"]
    ]

    lines |> Enum.reject(&is_nil/1) |> Enum.join("\n")
  end

  @spec sections(Reference.entry()) :: [{String.t(), String.t()}]
  defp sections(entry) do
    examples =
      entry["examples"]
      |> Enum.sort()
      |> Enum.with_index()
      |> Enum.map(fn {{name, source}, index} ->
        key = if index == 0, do: "example", else: "example-" <> name
        {key, "Example\n```elixir\n" <> String.trim_trailing(source) <> "\n```"}
      end)

    usage =
      entry["markdown"]
      |> String.replace(~r/^## [^\n]+\n\s*```elixir\n.*?^```\n?/ms, "")
      |> String.trim()

    types =
      case entry["spec"] do
        [] -> []
        specs -> [{"types", "Types\n```elixir\n" <> Enum.join(specs, "\n") <> "\n```"}]
      end

    examples ++ [{"usage", "Usage\n" <> usage}] ++ types
  end

  @spec fit_sections(String.t(), String.t(), [{String.t(), String.t()}]) :: String.t()
  defp fit_sections(summary, id, sections) do
    links = Enum.map(sections, fn {key, _} -> id <> "#" <> key end)
    reserve = byte_size(section_links(links))

    {text, omitted} =
      Enum.reduce(sections, {summary, []}, fn {key, section}, {text, omitted} ->
        candidate = text <> "\n\n" <> section

        if byte_size(candidate) + reserve <= @max_result_bytes,
          do: {candidate, omitted},
          else: {text, [id <> "#" <> key | omitted]}
      end)

    text <> section_links(Enum.reverse(omitted))
  end

  @spec section_links([String.t()]) :: String.t()
  defp section_links([]), do: ""
  defp section_links(ids), do: "\n\nMore Help: " <> Enum.join(ids, ", ")

  @spec result(String.t(), String.t(), String.t()) :: answer()
  defp result(status, header, text), do: %{"status" => status, "text" => header <> "\n\n" <> text}
end
