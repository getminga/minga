defmodule Minga.Help.Reference.Builder do
  @moduledoc false

  alias Minga.Help.Docs
  alias Minga.Help.Reference

  @typep definition :: {:function | :macro, atom(), non_neg_integer()}
  @typep exclusions :: %{definition() => String.t()}

  # These exports serve the editor and loader.
  # A docstring can help maintainers without making the definition a supported config operation.
  @config_exclusions %{
    {:function, :__keymap_scope__, 2} => "Rewrites the binding scope for keymap/2",
    {:function, :config_code_folder, 1} => "Prepares a loader-owned extension source",
    {:function, :config_eval_error, 0} => "Reports loader state to startup recovery",
    {:function, :config_eval_failure, 0} => "Reports loader state to startup recovery",
    {:function, :config_path, 0} => "Resolves the active profile for the loader",
    {:function, :expand_config_path, 1} => "Resolves paths relative to the active load",
    {:function, :extension_schema, 1} => "Reads the extension runtime's schema registry",
    {:function, :filetype_completions, 0} => "Provides completion items to the editor",
    {:function, :get_lsp_settings, 2} => "Merges settings for the language server launcher",
    {:function, :gui_settings_path, 0} => "Locates the GUI-owned settings overlay",
    {:function, :load_error, 0} => "Reports loader state to startup recovery",
    {:function, :option_name_completions, 0} => "Provides completion items to the editor",
    {:function, :option_value_completions, 1} => "Provides completion items to the editor",
    {:function, :project_config_message, 0} => "Formats loader state for the editor",
    {:function, :read_config_named_file, 1} => "Reads source for the extension loader",
    {:function, :register_command, 3} => "Implements command/3 registration and dispatch",
    {:function, :register_declared_command, 5} =>
      "Implements command/4 registration and dispatch",
    {:function, :register_extension_schema, 3} => "Registers schemas during extension startup",
    {:function, :register_modeline_segment, 3} => "Implements modeline_segment/2 and /3",
    {:function, :reload, 0} => "Re-evaluates config through the editor's loader",
    {:function, :reload, 1} => "Re-evaluates config through the editor's loader",
    {:function, :reload_outcome, 0} => "Reports the editor's config reload outcome",
    {:function, :reload_outcome, 1} => "Reports the editor's config reload outcome",
    {:function, :set_extension_option_for_filetype, 4} =>
      "Installs loader-owned extension overrides",
    {:function, :valid_option_names, 0} => "Supplies the editor's option inventory",
    {:function, :validate_option, 2} => "Validates values for editor-owned settings changes",
    {:function, :wrap_with_advice, 2} => "Composes the editor's command dispatch chain"
  }

  @editor_exclusions %{
    {:macro, :__before_compile__, 1} => "Emits the extension manifest's schema exports",
    {:macro, :__using__, 1} => "Imports the editor extension DSL and declares the behaviour",
    {:macro, :capability, 2} => "Declares an extension capability without adding a command",
    {:macro, :editor_event_handler, 3} => "Declares an extension event handler",
    {:macro, :keybind, 4} => "Declares an extension binding",
    {:macro, :keybind, 5} => "Declares a filetype-scoped extension binding",
    {:macro, :load_policy, 1} => "Sets when an admitted extension starts",
    {:macro, :modeline_segment, 3} => "Declares an extension modeline segment"
  }

  @doc "Builds the versioned Help reference from the original application BEAM files."
  @spec build!(Path.t(), String.t()) :: binary()
  def build!(ebin, version) when is_binary(version) do
    case Reference.module_digests(ebin) do
      {:ok, digests} ->
        payload = payload!(ebin, version, digests)

        if Reference.valid_payload?(payload, version, digests) do
          JSON.encode!(payload)
        else
          raise ArgumentError, "invalid or incomplete Help reference"
        end

      {:error, _reason} ->
        raise ArgumentError, "missing contributing Help BEAM files in #{ebin}"
    end
  end

  @doc false
  @spec payload!(Path.t(), String.t(), [map()]) :: map()
  def payload!(ebin, version, digests) do
    entries =
      Reference.modules()
      |> Enum.flat_map(fn module ->
        path = Path.join(ebin, "#{module}.beam")
        entries!(path, exclusions(module))
      end)
      |> Enum.sort_by(& &1["id"])

    %{
      "format_version" => Reference.format_version(),
      "app_version" => version,
      "entries" => entries,
      "modules" => digests
    }
  end

  @spec exclusions(module()) :: exclusions()
  defp exclusions(Minga.Config), do: @config_exclusions
  defp exclusions(Minga.Extension.Editor), do: @editor_exclusions
  defp exclusions(_module), do: %{}

  @doc "Inventories one original BEAM and builds its declared supported entries."
  @spec entries!(Path.t(), exclusions()) :: [Reference.entry()]
  def entries!(beam_path, exclusions) do
    beam = File.read!(beam_path)

    case {:beam_lib.chunks(beam, [:exports]), Code.fetch_docs(beam_path)} do
      {{:ok, {module, [exports: exports]}}, {:docs_v1, _, :elixir, "text/markdown", _, _, docs}} ->
        specs = read_specs(beam)
        inventory(module, exports, docs, specs, exclusions)

      _unavailable ->
        raise ArgumentError, "missing Help export inventory or documentation for #{beam_path}"
    end
  end

  @spec inventory(
          module(),
          [{atom(), non_neg_integer()}],
          [Docs.doc_entry()],
          [Docs.spec_entry()],
          exclusions()
        ) ::
          [Reference.entry()]
  defp inventory(module, exports, docs, specs, exclusions) do
    definitions =
      for {{kind, _, _} = key, _, _, _, _} = doc <- docs,
          kind in [:function, :macro],
          do: {key, doc}

    claimed = Enum.flat_map(definitions, fn {_key, doc} -> callables(doc) end)
    exported = exports |> Enum.flat_map(&export_definition/1) |> MapSet.new()
    documented = MapSet.new(claimed)

    if MapSet.size(documented) != length(claimed) or not MapSet.subset?(documented, exported) do
      raise ArgumentError, "inconsistent Help arities in #{inspect(module)}"
    end

    # Public exports without a docs entry still need an explicit decision.
    undocumented = for key <- MapSet.difference(exported, documented), do: {key, nil}
    keys = MapSet.new(definitions ++ undocumented, &elem(&1, 0))

    Enum.each(exclusions, fn {key, reason} ->
      unless MapSet.member?(keys, key) and is_binary(reason) and String.trim(reason) != "" do
        raise ArgumentError, "stale or unexplained Help exclusion for #{id(module, key)}"
      end
    end)

    Enum.flat_map(definitions ++ undocumented, fn {key, doc} ->
      decide(module, key, doc, specs, exclusions)
    end)
  end

  @spec export_definition({atom(), non_neg_integer()}) :: [definition()]
  defp export_definition({:__info__, 1}), do: []
  defp export_definition({:module_info, arity}) when arity in [0, 1], do: []

  defp export_definition({name, arity}) do
    case Atom.to_string(name) do
      "MACRO-" <> macro when arity > 0 -> [{:macro, String.to_atom(macro), arity - 1}]
      _function -> [{:function, name, arity}]
    end
  end

  @spec callables(Docs.doc_entry()) :: [definition()]
  defp callables({{kind, name, arity}, _, _, _, metadata}) do
    case Map.get(metadata, :defaults, 0) do
      defaults when is_integer(defaults) and defaults >= 0 and defaults <= arity ->
        for callable_arity <- (arity - defaults)..arity, do: {kind, name, callable_arity}

      _invalid ->
        raise ArgumentError, "invalid Help defaults for #{kind} #{name}/#{arity}"
    end
  end

  @spec decide(module(), definition(), Docs.doc_entry() | nil, [Docs.spec_entry()], exclusions()) ::
          [Reference.entry()]
  defp decide(module, key, doc, specs, exclusions) do
    metadata = if doc, do: elem(doc, 4), else: %{}

    case {Map.fetch(metadata, :minga_help), Map.has_key?(exclusions, key)} do
      {:error, true} ->
        []

      {{:ok, context}, false} when context in [:config, :command, :extension] ->
        [supported_entry(module, doc, specs, context)]

      {:error, false} ->
        raise ArgumentError, "unclassified Help export #{id(module, key)}"

      _invalid ->
        raise ArgumentError, "ambiguous or invalid Help decision for #{id(module, key)}"
    end
  end

  @spec supported_entry(
          module(),
          Docs.doc_entry(),
          [Docs.spec_entry()],
          :config | :command | :extension
        ) :: Reference.entry()
  defp supported_entry(
         module,
         {{kind, name, _arity} = key, _, signatures, docs, metadata} = doc,
         specs,
         context
       ) do
    with %{"en" => markdown} when is_binary(markdown) <- docs,
         [summary | _] <- String.split(markdown, "\n", trim: true),
         [_ | _] <- signatures do
      origin = inspect(module)
      aliases = callables(doc) -- [key]
      spec_name = if kind == :macro, do: {:macro, name}, else: name

      %{
        "id" => id(module, key),
        "kind" => Atom.to_string(kind),
        "aliases" => aliases |> Enum.map(&id(module, &1)) |> Enum.sort(),
        "context" => Atom.to_string(context),
        "signature" => Enum.map(signatures, &"#{origin}.#{&1}"),
        "spec" =>
          Enum.flat_map([key | aliases], fn {_, _, arity} ->
            Docs.format_matching_specs(specs, spec_name, arity)
          end),
        "summary" => String.trim(summary),
        "markdown" => markdown,
        "origin" => origin,
        "examples" => examples!(markdown, Map.get(metadata, :minga_examples, [])),
        "search_phrases" => Map.get(metadata, :minga_search, []),
        "search_shorthand" => Map.get(metadata, :minga_search_shorthand, [])
      }
      |> add_prerequisite(context)
    else
      _unavailable -> raise ArgumentError, "supported Help export #{id(module, key)} needs docs"
    end
  end

  @spec add_prerequisite(Reference.entry(), :config | :command | :extension) :: Reference.entry()
  defp add_prerequisite(entry, :extension),
    do: Map.put(entry, "prerequisite", Reference.extension_prerequisite())

  defp add_prerequisite(entry, _context), do: entry

  @spec examples!(String.t(), [{atom(), String.t()}]) :: %{String.t() => String.t()}
  defp examples!(markdown, examples) do
    Map.new(examples, fn {name, heading} ->
      pattern = ~r/^## #{Regex.escape(heading)}\n\s*```elixir\n(.*?)^```$/ms

      case Regex.scan(pattern, markdown, capture: :all_but_first) do
        [[source]] when source != "" -> {Atom.to_string(name), source}
        _missing -> raise ArgumentError, "missing or ambiguous Help example #{name}"
      end
    end)
  end

  @spec read_specs(binary()) :: [Docs.spec_entry()]
  defp read_specs(beam) do
    case Code.Typespec.fetch_specs(beam) do
      {:ok, specs} -> specs
      :error -> []
    end
  end

  @spec id(module(), definition()) :: String.t()
  defp id(module, {_kind, name, arity}), do: "#{inspect(module)}.#{name}/#{arity}"
end
