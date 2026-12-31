defmodule MingaEditor.UI.Picker.HelpSource do
  @moduledoc """
  Picker source for the installed Help reference and separate general Elixir symbols.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Help.Docs
  alias Minga.Help.Reference
  alias Minga.Help.Search
  alias MingaEditor.Commands.Help
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Source

  @type arity_t :: non_neg_integer()
  @type module_exports :: {module(), [{atom(), arity_t()}]}

  @cache_key {__MODULE__, :candidates}

  @reference_groups %{
    "config" => "Supported configuration",
    "command" => "Supported custom commands",
    "extension" => "Supported extensions",
    "reference" => "Public reference"
  }

  @impl true
  @spec title() :: String.t()
  def title, do: "Describe function"

  @impl true
  @spec title(Context.t()) :: String.t()
  def title(%Context{}) do
    case Reference.load() do
      {:ok, _reference} ->
        title()

      {:error, :reference_unavailable} ->
        "Describe function · Help reference unavailable"
    end
  end

  @impl true
  @spec row_layout() :: Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "describe"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{} = context), do: elem(prepare(context), 0)

  @doc "Loads the installed reference for browsing symbols and resolving pasted Help links."
  @spec prepare(Context.t()) :: {[Item.t()], MingaEditor.UI.Picker.search_mode()}
  def prepare(%Context{}) do
    general = module_exports() |> cached_candidates()

    case Reference.load() do
      {:ok, reference} -> {include_reference(general, reference), {:help, reference}}
      {:error, :reference_unavailable} = error -> {general, {:help, error}}
    end
  end

  @doc "Lists installed reference IDs first and deduplicates labels in the general symbol browser."
  @spec include_reference([Item.t()], Reference.t()) :: [Item.t()]
  def include_reference(general, reference) do
    documented =
      reference
      |> Reference.entries()
      |> Enum.flat_map(&reference_items/1)
      |> Enum.sort_by(& &1.label)

    documented_labels = MapSet.new(documented, & &1.label)
    documented ++ Enum.reject(general, &MapSet.member?(documented_labels, &1.label))
  end

  @impl true
  @spec enrich([Item.t()]) :: [Item.t()]
  def enrich(items) when is_list(items) do
    summaries_by_module =
      items
      |> Enum.flat_map(&item_module/1)
      |> Enum.uniq()
      |> Enum.reject(&installed_module?/1)
      |> Map.new(fn module -> {module, Docs.fetch_summaries(module)} end)

    Enum.map(items, &apply_summary(&1, summaries_by_module))
  end

  @doc false
  @spec candidates_from_exports([module_exports()]) :: [Item.t()]
  def candidates_from_exports(entries) when is_list(entries), do: build_candidates(entries)

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:reference, id}}, state) when is_binary(id),
    do: show_installed_page(state, id, :unknown)

  def on_select(%Item{id: {:module, module}, label: id}, state) when is_atom(module) do
    if installed_module?(module),
      do: show_installed_page(state, id, :present),
      else: Help.show_in_help_buffer(state, Docs.format_module(module), filetype: :markdown)
  end

  def on_select(%Item{id: {:function, module, function, arity}, label: id}, state)
      when is_atom(module) and is_atom(function) and is_integer(arity) and arity >= 0 do
    if installed_module?(module) do
      show_installed_page(state, id, :present)
    else
      Help.show_in_help_buffer(state, Docs.format_function(module, function, arity),
        filetype: :markdown
      )
    end
  end

  def on_select(_item, state), do: state

  @spec installed_module?(module()) :: boolean()
  defp installed_module?(module), do: Application.get_application(module) == :minga

  @spec show_installed_page(term(), String.t(), :present | :unknown) :: term()
  defp show_installed_page(state, target, symbol) do
    {id, heading} =
      case Search.section_query(target) do
        {id, heading, _offset} -> {id, heading}
        nil -> {target, nil}
      end

    {content, line} = installed_page(id, heading, symbol)
    Help.show_in_help_buffer(state, content, filetype: :markdown, cursor_line: line)
  end

  @spec installed_page(String.t(), String.t() | nil, :present | :unknown) ::
          {String.t(), non_neg_integer()}
  defp installed_page(id, heading, symbol) do
    with {:ok, reference} <- Reference.load(),
         {:ok, entry} <- Reference.lookup(reference, id) do
      entry |> Docs.format_reference(Reference.build(reference)) |> locate_heading(heading)
    else
      {:error, :reference_unavailable} ->
        {Docs.unavailable_reference_message(), 0}

      :not_found when symbol == :present ->
        {"`#{id}` exists, but has no public documentation in this build’s Help reference.", 0}

      :not_found ->
        {"`#{id}` is not listed in this build’s Help reference.", 0}
    end
  end

  @spec locate_heading(String.t(), String.t() | nil) :: {String.t(), non_neg_integer()}
  defp locate_heading(content, heading) when heading in [nil, "page"], do: {content, 0}

  defp locate_heading(content, heading) do
    case Docs.heading(content, heading) do
      {line, _text} -> {content, line}
      nil -> {"No section `#{heading}` in this Help page.\n\n" <> content, 0}
    end
  end

  @spec reference_items(Reference.entry()) :: [Item.t()]
  defp reference_items(%{"id" => id, "aliases" => aliases} = entry) do
    canonical = reference_item(entry, id)
    [canonical | Enum.map(aliases, &%{canonical | id: {:reference, &1}, label: &1})]
  end

  @doc "Displays an installed target, including its heading when opened from a link."
  @spec reference_item(Reference.entry(), String.t()) :: Item.t()
  def reference_item(
        %{"kind" => kind, "summary" => summary, "search_phrases" => phrases} = entry,
        target
      ) do
    %Item{
      id: {:reference, target},
      label: target,
      description: summary,
      annotation: kind,
      group: Map.fetch!(@reference_groups, entry["context"]),
      search_text: Enum.join(phrases, " ")
    }
  end

  @spec cached_candidates([module_exports()]) :: [Item.t()]
  defp cached_candidates(entries) do
    case :persistent_term.get(@cache_key, :missing) do
      {^entries, candidates} -> candidates
      _missing_or_stale -> build_and_cache_candidates(entries)
    end
  end

  @spec build_and_cache_candidates([module_exports()]) :: [Item.t()]
  defp build_and_cache_candidates(entries) do
    candidates = build_candidates(entries)
    :persistent_term.put(@cache_key, {entries, candidates})
    candidates
  end

  @spec build_candidates([module_exports()]) :: [Item.t()]
  defp build_candidates(entries) do
    entries
    |> Enum.flat_map(&module_items/1)
    |> Enum.sort_by(& &1.label)
  end

  @spec module_exports() :: [module_exports()]
  defp module_exports do
    loaded_modules = Enum.map(:code.all_loaded(), fn {module, _path} -> module end)
    app_modules = Application.spec(:minga, :modules) || []

    (loaded_modules ++ app_modules)
    |> Enum.uniq()
    |> Enum.filter(fn module -> public_elixir_module?(module) and Code.ensure_loaded?(module) end)
    |> Enum.sort_by(&Atom.to_string/1)
    |> Enum.flat_map(&module_export/1)
  end

  @spec public_elixir_module?(module()) :: boolean()
  defp public_elixir_module?(module) when is_atom(module) do
    name = Atom.to_string(module)

    String.starts_with?(name, "Elixir.") and not generated_or_internal_module?(name)
  end

  @spec generated_or_internal_module?(String.t()) :: boolean()
  defp generated_or_internal_module?(name) do
    String.contains?(name, [".$", ".-", ".__", ".Protocol."]) or
      String.starts_with?(name, "Elixir.JSON.Encoder.") or
      String.starts_with?(name, "Elixir.Inspect.") or
      String.starts_with?(name, "Elixir.Collectable.") or
      String.starts_with?(name, "Elixir.Enumerable.") or
      String.starts_with?(name, "Elixir.String.Chars.")
  end

  @spec module_items(module_exports()) :: [Item.t()]
  defp module_items({module, functions}) do
    [module_item(module) | function_items(module, functions)]
  end

  @spec item_module(Item.t()) :: [module()]
  defp item_module(%Item{id: {:module, module}}) when is_atom(module), do: [module]

  defp item_module(%Item{id: {:function, module, _function, _arity}}) when is_atom(module),
    do: [module]

  defp item_module(_item), do: []

  @spec apply_summary(Item.t(), %{module() => Docs.summaries()}) :: Item.t()
  defp apply_summary(%Item{id: {:module, module}} = item, summaries_by_module) do
    {mod_summary, _fn_summaries} = Map.get(summaries_by_module, module, {"", %{}})
    %{item | description: mod_summary}
  end

  defp apply_summary(%Item{id: {:function, module, function, arity}} = item, summaries_by_module) do
    {_mod_summary, fn_summaries} = Map.get(summaries_by_module, module, {"", %{}})
    %{item | description: Map.get(fn_summaries, {function, arity}, "")}
  end

  defp apply_summary(item, _summaries_by_module), do: item

  @spec module_item(module()) :: Item.t()
  defp module_item(module) do
    %Item{
      id: {:module, module},
      label: inspect(module),
      description: "",
      annotation: "module",
      group: "General symbols"
    }
  end

  @spec module_export(module()) :: [module_exports()]
  defp module_export(module) do
    functions =
      module.__info__(:functions)
      |> Enum.reject(&internal_function?/1)
      |> Enum.sort()

    [{module, functions}]
  rescue
    UndefinedFunctionError -> []
  end

  @spec function_items(module(), [{atom(), arity_t()}]) :: [Item.t()]
  defp function_items(module, functions) do
    Enum.map(functions, fn {function, arity} -> function_item(module, function, arity) end)
  end

  @spec internal_function?({atom(), arity_t()}) :: boolean()
  defp internal_function?({function, _arity}) do
    function
    |> Atom.to_string()
    |> String.starts_with?("__")
  end

  @spec function_item(module(), atom(), arity_t()) :: Item.t()
  defp function_item(module, function, arity) do
    %Item{
      id: {:function, module, function, arity},
      label: "#{inspect(module)}.#{function}/#{arity}",
      description: "",
      annotation: "function",
      group: "General symbols"
    }
  end
end
