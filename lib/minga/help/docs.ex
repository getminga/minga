defmodule Minga.Help.Docs do
  @moduledoc """
  Formats the installed reference and general symbol documentation for the Help buffer.
  """

  alias Minga.Help.Reference

  @type arity_t :: non_neg_integer()
  @type docs_result :: {:ok, docs_payload()} | :error
  @type docs_payload :: %{
          required(:format) => String.t(),
          required(:moduledoc) => doc_content(),
          required(:docs) => [doc_entry()]
        }
  @type doc_content :: map() | String.t() | :none | :hidden | nil
  @type doc_entry :: {doc_id(), term(), [String.t()], doc_content(), map()}
  @type doc_id :: {:function | :macro | :callback | :macrocallback | :type, atom(), arity_t()}
  @type summaries :: {String.t(), %{{atom(), arity_t()} => String.t()}}
  @type spec_entry :: {{atom(), arity_t()}, [tuple()]}

  @no_docs "No documentation available"
  @missing_reference_docs "This symbol is present in the installed reference, but no public documentation was supplied."

  @doc "Formats the moduledoc for `module` as markdown."
  @spec format_module(module()) :: String.t()
  def format_module(module) when is_atom(module) do
    with {:ok, %{format: "text/markdown", moduledoc: moduledoc}} <- fetch_docs(module),
         {:ok, doc} <- doc_text(moduledoc) do
      ["# #{inspect(module)}", "", doc]
      |> Enum.join("\n")
      |> ensure_trailing_newline()
    else
      _ -> @no_docs
    end
  end

  @doc "Formats the docs, signature, and specs for a loaded function or macro."
  @spec format_function(module(), atom(), arity_t()) :: String.t()
  def format_function(module, function, arity)
      when is_atom(module) and is_atom(function) and is_integer(arity) and arity >= 0 do
    with {:ok, %{format: "text/markdown", docs: docs}} <- fetch_docs(module),
         {:ok, {{kind, ^function, documented_arity}, _line, signatures, doc, _metadata}} <-
           find_callable_doc(docs, function, arity),
         {:ok, doc_text} <- doc_text(doc) do
      [
        "# #{inspect(module)}.#{function}/#{arity}",
        "",
        signature_block(module, function, signatures),
        "",
        spec_block(module, spec_name(kind, function), documented_arity),
        "",
        doc_text
      ]
      |> Enum.join("\n")
      |> ensure_trailing_newline()
    else
      _ -> @no_docs
    end
  end

  @doc "Explains a failed installation separately from a missing page or symbol."
  @spec unavailable_reference_message() :: String.t()
  def unavailable_reference_message do
    "This installation is missing a valid Help reference for its build. Reinstall Minga to restore its Help pages."
  end

  @doc "Formats one canonical entry from the installed reference as markdown."
  @spec format_reference(Reference.entry()) :: String.t()
  @spec format_reference(Reference.entry(), String.t() | nil) :: String.t()
  def format_reference(entry, build \\ nil)

  def format_reference(
        %{
          "id" => id,
          "kind" => kind,
          "context" => context,
          "aliases" => aliases,
          "signature" => signatures,
          "spec" => specs,
          "markdown" => markdown
        } = entry,
        build
      ) do
    aliases = Enum.map_join(aliases, ", ", &"`#{&1}`")
    declarations = for lines <- [signatures, specs], lines != [], do: fenced_elixir(lines)
    markdown = reference_documentation(entry, markdown)

    body =
      if context == "extension" and map_size(entry["examples"]) > 0,
        do: [markdown | declarations],
        else: declarations ++ [markdown]

    [
      "# #{id}",
      reference_context(kind, context),
      reference_sources(entry["sources"]),
      if(build, do: "Installed build: #{build}. Live availability is not checked by this page."),
      entry["prerequisite"],
      if(aliases != "", do: "Also available as #{aliases}.")
      | body
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
    |> ensure_trailing_newline()
  end

  @spec reference_context(String.t(), String.t()) :: String.t()
  defp reference_context(kind, "config"), do: "Supported #{kind} for `config.exs`."

  defp reference_context(kind, "command"),
    do: "Supported #{kind} for custom commands."

  defp reference_context(kind, "extension"), do: "Supported #{kind} for extensions."

  defp reference_context("guide", "reference"), do: "Guide for this build."

  defp reference_context(kind, "reference"),
    do: "Reference-only #{kind}. Not a supported customization API."

  @spec reference_sources([String.t()]) :: String.t()
  defp reference_sources(sources) do
    "Documentation: " <>
      Enum.map_join(sources, ", ", fn
        "minga" -> "Minga"
        "minga_sdk" -> "Minga SDK"
      end) <> "."
  end

  @spec reference_documentation(Reference.entry(), String.t()) :: String.t()
  defp reference_documentation(%{"documentation" => "missing", "kind" => "module"}, markdown)
       when markdown != "",
       do: @missing_reference_docs <> "\n\n" <> markdown

  defp reference_documentation(%{"documentation" => "missing"}, _markdown),
    do: @missing_reference_docs

  defp reference_documentation(_entry, markdown), do: markdown

  @doc "Finds a Markdown heading outside code fences, returning its line and the page from there."
  @spec heading(String.t(), String.t()) :: {non_neg_integer(), String.t()} | nil
  def heading(markdown, anchor), do: find_heading(markdown, anchor, nil, 0)

  @spec find_heading(String.t(), String.t(), String.t() | nil, non_neg_integer()) ::
          {non_neg_integer(), String.t()} | nil
  defp find_heading("", _anchor, _fence, _line), do: nil

  defp find_heading(markdown, anchor, fence, index) do
    [line | rest] = :binary.split(markdown, "\n")
    next = List.first(rest, "")

    case Regex.run(~r/\A {0,3}(`{3,}|~{3,})(.*)\z/, line, capture: :all_but_first) do
      [marker, suffix] ->
        find_heading(next, anchor, next_fence(fence, marker, suffix), index + 1)

      nil ->
        if is_nil(fence) and heading_matches?(line, anchor),
          do: {index, markdown},
          else: find_heading(next, anchor, fence, index + 1)
    end
  end

  @spec next_fence(String.t() | nil, String.t(), String.t()) :: String.t() | nil
  defp next_fence(nil, marker, _suffix), do: marker

  defp next_fence(fence, marker, suffix) do
    if String.starts_with?(marker, fence) and String.trim(suffix) == "", do: nil, else: fence
  end

  @spec heading_matches?(String.t(), String.t()) :: boolean()
  defp heading_matches?(line, anchor) do
    case Regex.run(~r/\A {0,3}\#{1,6}[ \t]+(.+)\z/u, line, capture: :all_but_first) do
      [heading] ->
        text = String.replace(heading, ~r/\[([^\]]+)\]\([^)]+\)/u, "\\1")
        heading_id(text) == anchor or exdoc_heading_id(text) == anchor

      nil ->
        false
    end
  end

  @spec heading_id(String.t()) :: String.t()
  defp heading_id(heading) do
    heading
    |> String.replace(~r/[^\p{L}\p{N}\s_-]/u, "")
    |> String.replace(~r/[\s-]+/u, "-")
    |> String.trim("-")
    |> String.downcase()
  end

  @spec exdoc_heading_id(String.t()) :: String.t()
  defp exdoc_heading_id(heading) do
    heading
    |> String.replace(~r/&#\d+;|&[A-Za-z0-9]+;/, "")
    |> String.replace(~r/\W+/u, "-")
    |> String.trim("-")
    |> String.downcase()
  end

  @doc "Returns the first non-empty line of the moduledoc and each function doc for `module`, or empty fallbacks when unavailable."
  @spec fetch_summaries(module()) :: summaries()
  def fetch_summaries(module) when is_atom(module) do
    case fetch_docs(module) do
      {:ok, %{format: "text/markdown", moduledoc: moduledoc, docs: docs}} ->
        {first_line(moduledoc), function_summaries(docs)}

      _ ->
        {"", %{}}
    end
  end

  @spec fetch_docs(module()) :: docs_result()
  defp fetch_docs(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _anno, _language, format, moduledoc, _metadata, docs} ->
        {:ok, %{format: format, moduledoc: moduledoc, docs: docs}}

      _ ->
        :error
    end
  end

  @spec find_callable_doc([doc_entry()], atom(), arity_t()) :: {:ok, doc_entry()} | :error
  defp find_callable_doc(docs, function, arity) do
    case Enum.find(docs, &callable_doc?(&1, function, arity)) do
      nil -> :error
      doc -> {:ok, doc}
    end
  end

  @spec callable_doc?(doc_entry(), atom(), arity_t()) :: boolean()
  defp callable_doc?(
         {{kind, function, documented_arity}, _line, _signatures, _doc, metadata},
         function,
         arity
       )
       when kind in [:function, :macro] do
    arity <= documented_arity and arity >= documented_arity - Map.get(metadata, :defaults, 0)
  end

  defp callable_doc?(_entry, _function, _arity), do: false

  @spec doc_text(doc_content()) :: {:ok, String.t()} | :error
  defp doc_text(%{"en" => doc}) when is_binary(doc), do: {:ok, doc}
  defp doc_text(doc) when is_binary(doc), do: {:ok, doc}
  defp doc_text(_doc), do: :error

  @spec first_line(doc_content()) :: String.t()
  defp first_line(content) do
    case doc_text(content) do
      {:ok, doc} ->
        doc
        |> String.split("\n")
        |> Stream.map(&String.trim/1)
        |> Enum.find("", &(&1 != ""))

      :error ->
        ""
    end
  end

  @spec function_summaries([doc_entry()]) :: %{{atom(), arity_t()} => String.t()}
  defp function_summaries(docs) do
    for {{:function, name, arity}, _line, _sigs, doc, _meta} <- docs,
        summary = first_line(doc),
        summary != "",
        into: %{} do
      {{name, arity}, summary}
    end
  end

  @spec signature_block(module(), atom(), [String.t()]) :: String.t()
  defp signature_block(module, function, signatures) do
    signatures
    |> module_qualified_signatures(module, function)
    |> fenced_elixir()
  end

  @spec module_qualified_signatures([String.t()], module(), atom()) :: [String.t()]
  defp module_qualified_signatures([], module, function),
    do: ["#{inspect(module)}.#{function}(...)"]

  defp module_qualified_signatures(signatures, module, _function) do
    Enum.map(signatures, fn signature -> "#{inspect(module)}.#{signature}" end)
  end

  @type spec_name :: atom() | {:macro, atom()}

  @spec spec_name(:function | :macro, atom()) :: spec_name()
  defp spec_name(:macro, name), do: {:macro, name}
  defp spec_name(:function, name), do: name

  @spec spec_block(module(), spec_name(), arity_t()) :: String.t()
  defp spec_block(module, function, arity) do
    case specs(module, function, arity) do
      [] -> "No @spec available"
      specs -> fenced_elixir(specs)
    end
  end

  @spec specs(module(), spec_name(), arity_t()) :: [String.t()]
  defp specs(module, function, arity) do
    case Code.Typespec.fetch_specs(module) do
      {:ok, specs} -> format_matching_specs(specs, function, arity)
      _ -> []
    end
  end

  @doc "Formats all matching BEAM specs, removing the implicit caller from macro specs."
  @spec format_matching_specs([spec_entry()], spec_name(), arity_t()) :: [String.t()]
  def format_matching_specs(specs, {:macro, name}, arity) do
    beam_name = "MACRO-#{name}"

    for {{export, export_arity}, spec_list} <- specs,
        Atom.to_string(export) == beam_name and export_arity == arity + 1,
        spec <- spec_list do
      quoted = name |> Code.Typespec.spec_to_quoted(spec) |> drop_macro_caller()
      "@spec #{Macro.to_string(quoted)}"
    end
  end

  def format_matching_specs(specs, name, arity) do
    for {{^name, ^arity}, spec_list} <- specs, spec <- spec_list do
      "@spec #{Macro.to_string(Code.Typespec.spec_to_quoted(name, spec))}"
    end
  end

  @spec drop_macro_caller(Macro.t()) :: Macro.t()
  defp drop_macro_caller({:when, metadata, [spec, constraints]}),
    do: {:when, metadata, [drop_macro_caller(spec), constraints]}

  defp drop_macro_caller({:"::", metadata, [{name, call_metadata, [_caller | args]}, result]}),
    do: {:"::", metadata, [{name, call_metadata, args}, result]}

  @spec fenced_elixir([String.t()]) :: String.t()
  defp fenced_elixir(lines) do
    ["```elixir", Enum.join(lines, "\n"), "```"]
    |> Enum.join("\n")
  end

  @spec ensure_trailing_newline(String.t()) :: String.t()
  defp ensure_trailing_newline(content) do
    if String.ends_with?(content, "\n"), do: content, else: content <> "\n"
  end
end
