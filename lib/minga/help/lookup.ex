defmodule Minga.Help.Lookup do
  @moduledoc "The shared, bounded lookup of supported operations in installed Minga Help."

  alias Minga.Help.Reference
  alias Minga.Help.Search

  @name "minga_help"
  @description "Find supported Minga operations and examples by task or exact ID. When Help reports an unsupported step, show the supported part and end the search."
  @max_query_bytes 1_024
  @max_result_bytes 2_048

  @type host_role :: :host | :worker
  @type command_fact :: %{
          id: String.t(),
          name: String.t(),
          description: String.t(),
          origin: String.t(),
          keys: [String.t()] | :unknown,
          dispatch: String.t()
        }
  @type command_query :: :static | :all | {:name, String.t()}
  @type unavailable_reason :: :no_subject | :unverified | :reload_in_progress | :partial_config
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
    with {:ok, %{"query" => query}} <- validate(arguments),
         {:ok, static} <- resolve(arguments, role, &Reference.load/0) do
      {:ok, without_commands(static, query, :no_subject)}
    end
  end

  @doc "Keeps canonical API IDs on the static Help path."
  @spec command_query(String.t()) :: command_query()
  def command_query("command:" <> name), do: {:name, name}

  def command_query(query) do
    [id | _] = String.split(query, "#", parts: 2)
    if Search.qualified_name?(id), do: :static, else: :all
  end

  @doc "Adds the current permitted command facts to a bounded Help answer."
  @spec with_commands(answer(), String.t(), [command_fact()]) :: answer()
  def with_commands(static, query, facts) do
    {heading, hits, status, static} =
      case command_query(query) do
        {:name, _name} ->
          {"Current editor command:", facts, "entry", replace_body(static, "")}

        :all ->
          {"Current editor commands:", Search.command_matches(facts, query, 3), "matches", static}
      end

    case hits do
      [] ->
        if heading == "Current editor command:",
          do: %{
            "status" => "not_found",
            "text" => live_header(static) <> "\n\nNo visible command matches."
          },
          else: append_verified_miss(static)

      hits ->
        live = live_header(static) <> "\n\n" <> heading
        live = append_commands(live, hits)
        live = live <> "\nDispatch eligibility does not grant permission to execute a command."
        {_header, body} = split_answer(static)

        text =
          if body != "" and byte_size(live <> "\n\n" <> body) <= @max_result_bytes,
            do: live <> "\n\n" <> body,
            else: live

        status = if static["status"] == "unsupported", do: "unsupported", else: status
        %{"status" => status, "text" => text}
    end
  end

  @doc "Keeps installed Help available when the current editor could not be inspected."
  @spec without_commands(answer(), String.t(), unavailable_reason()) :: answer()
  def without_commands(static, query, reason) do
    {header, body} = split_answer(static)
    explanation = command_unavailable(reason)
    text = header <> " " <> explanation

    case command_query(query) do
      {:name, _name} ->
        %{"status" => "unavailable", "text" => text}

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

  @spec append_commands(String.t(), [command_fact()]) :: String.t()
  defp append_commands(text, commands) do
    Enum.reduce_while(commands, text, fn command, acc ->
      rendered = acc <> "\n" <> format_command(command)
      if byte_size(rendered) <= @max_result_bytes - 80, do: {:cont, rendered}, else: {:halt, acc}
    end)
  end

  @spec format_command(command_fact()) :: String.t()
  defp format_command(fact) do
    keys =
      case fact.keys do
        :unknown -> "could not be verified in this context"
        [] -> "unbound"
        keys -> format_keys(keys)
      end

    "- #{quote_field(fact.id)} (#{quote_field(fact.origin)}): #{quote_field(fact.description)}. Effective keys: #{keys}. Dispatch: #{quote_field(fact.dispatch)}."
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
  defp quote_field(field), do: JSON.encode!(String.slice(field, 0, 160))

  @spec split_answer(answer()) :: {String.t(), String.t()}
  defp split_answer(%{"text" => text}) do
    case String.split(text, "\n\n", parts: 2) do
      [header, body] -> {header, body}
      [header] -> {header, ""}
    end
  end

  @spec replace_body(answer(), String.t()) :: answer()
  defp replace_body(answer, body) do
    {header, _old} = split_answer(answer)
    %{answer | "text" => header <> "\n\n" <> body}
  end

  @spec live_header(answer()) :: String.t()
  defp live_header(answer) do
    {header, _body} = split_answer(answer)
    String.replace_suffix(header, " Current availability is unverified.", "")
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
