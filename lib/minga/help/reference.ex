defmodule Minga.Help.Reference do
  @moduledoc """
  The versioned public Minga and SDK reference for this build.

  Canonical IDs and documented default arities resolve to the same page. Entries describe published contracts, not live editor state or permission to run an operation.
  """

  alias Minga.Help.Reference.Guide
  alias Minga.Help.Search.Index

  @format_version 3
  @extension_prerequisite "Restart Minga to install or change extension code"
  @required_examples [
    {"Minga.Config.command/3", "count_nonblank"},
    {"Minga.API.findings/3", "unfinished_comments"},
    {"Minga.Extension.Editor.command/3", "declare_command"},
    {"MingaEditor.Extension.Picker.open/3", "pick_note_file"}
  ]
  @identity_fields ~w(id kind aliases sources)

  @enforce_keys [:build, :entries, :by_id, :callables_by_name, :searchable]
  defstruct @enforce_keys

  @type entry :: %{required(String.t()) => term()}
  @opaque t :: %__MODULE__{
            build: String.t(),
            entries: [entry()],
            by_id: %{String.t() => entry()},
            callables_by_name: %{String.t() => [entry()]},
            searchable: [Index.document()]
          }
  @typep load_result :: {:ok, t()} | {:error, :reference_unavailable}

  @doc "Loads and indexes the immutable reference once for the running build."
  @spec load() :: load_result()
  def load do
    case :persistent_term.get(__MODULE__, :not_loaded) do
      :not_loaded -> :global.trans({__MODULE__, self()}, &load_once/0, [node()])
      reference -> {:ok, reference}
    end
  end

  @spec load_once() :: load_result()
  defp load_once do
    case :persistent_term.get(__MODULE__, :not_loaded) do
      :not_loaded ->
        with {:ok, reference} <-
               load_app(Application.app_dir(:minga), to_string(Application.spec(:minga, :vsn))) do
          :persistent_term.put(__MODULE__, reference)
          {:ok, reference}
        end

      reference ->
        {:ok, reference}
    end
  end

  @spec load_app(Path.t(), String.t()) :: load_result()
  defp load_app(app, version) do
    ebin = Path.join(app, "ebin")
    json = File.read(Path.join(app, "priv/help-reference.json"))
    receipt = File.read(Path.join(app, "help-reference.sha256"))
    inventory = File.read(Path.join(app, "help-reference.inventory.json"))

    with {:ok, payload, inventory} <- read_payload(json, receipt, inventory, app, version),
         {:ok, names} <- module_names(payload),
         {:ok, digests} <- module_digests(ebin, names) do
      validate(payload, version, digests, inventory)
    else
      _invalid -> {:error, :reference_unavailable}
    end
  end

  @doc "Returns the build that supplied this reference."
  @spec build(t()) :: String.t()
  def build(%__MODULE__{build: build}), do: build

  @doc "Lists canonical entries in stable ID order. Open a guide with lookup/2 to read its body."
  @spec entries(t()) :: [entry()]
  def entries(%__MODULE__{entries: entries}), do: entries

  @doc "Returns the normalized documents for local search."
  @spec search_entries(t()) :: [Index.document()]
  def search_entries(%__MODULE__{searchable: searchable}), do: searchable

  @doc "Resolves a canonical ID or a documented default arity."
  @spec lookup(t(), String.t()) :: {:ok, entry()} | :not_found | {:error, :reference_unavailable}
  def lookup(%__MODULE__{by_id: by_id}, id) when is_binary(id) do
    case Map.fetch(by_id, id) do
      {:ok, %{"kind" => "guide", "guide_body" => body} = entry} -> read_guide(entry, body)
      {:ok, entry} -> {:ok, entry}
      :error -> :not_found
    end
  end

  @doc "Lists canonical public functions and macros for a fully qualified name, in ID order."
  @spec callables_named(t(), String.t()) :: [entry()]
  def callables_named(%__MODULE__{callables_by_name: index}, qualified_name)
      when is_binary(qualified_name),
      do: Map.get(index, qualified_name, [])

  @spec read_guide(entry(), String.t()) :: {:ok, entry()} | {:error, :reference_unavailable}
  defp read_guide(entry, body) do
    case Guide.decode(body) do
      {:ok, markdown} ->
        {:ok, entry |> Map.delete("guide_body") |> Map.put("markdown", markdown)}

      :error ->
        {:error, :reference_unavailable}
    end
  end

  @doc "Returns the serialized reference format version."
  @spec format_version() :: pos_integer()
  def format_version, do: @format_version

  @doc "Returns the restart requirement shared by extension entries."
  @spec extension_prerequisite() :: String.t()
  def extension_prerequisite, do: @extension_prerequisite

  @doc false
  @spec digest(binary()) :: String.t()
  def digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  @doc "Reads code identities without loading the selected application modules."
  @spec module_digests(Path.t(), [String.t()]) ::
          {:ok, [map()]} | {:error, :reference_unavailable}
  def module_digests(ebin, names) do
    Enum.reduce_while(Enum.reverse(names), {:ok, []}, fn name, {:ok, digests} ->
      case module_digest(ebin, name) do
        {:ok, digest} -> {:cont, {:ok, [digest | digests]}}
        :error -> {:halt, {:error, :reference_unavailable}}
      end
    end)
  end

  @spec module_digest(Path.t(), String.t()) :: {:ok, map()} | :error
  defp module_digest(ebin, name) do
    if module_name?(name),
      do: read_module_digest(Path.join(ebin, "Elixir.#{name}.beam"), name),
      else: :error
  end

  @spec read_module_digest(Path.t(), String.t()) :: {:ok, map()} | :error
  defp read_module_digest(path, name) do
    case :beam_lib.md5(String.to_charlist(path)) do
      {:ok, {module, digest}} ->
        if inspect(module) == name,
          do: {:ok, %{"module" => name, "digest" => Base.encode16(digest, case: :lower)}},
          else: :error

      _invalid ->
        :error
    end
  end

  @doc "Validates and indexes a reference against the build's independent coverage receipt."
  @spec validate(term(), String.t(), [map()], term()) :: load_result()
  def validate(payload, version, digests, inventory) do
    case validate_entries(payload, version, digests, inventory) do
      {:ok, entries, by_id} ->
        {:ok,
         %__MODULE__{
           build: version,
           entries: entries,
           by_id: by_id,
           callables_by_name: index_callables(entries),
           searchable: Index.build(entries)
         }}

      {:error, _problem} ->
        {:error, :reference_unavailable}
    end
  end

  @spec index_callables([entry()]) :: %{String.t() => [entry()]}
  defp index_callables(entries) do
    entries
    |> Enum.filter(&(&1["kind"] in ["function", "macro"]))
    |> Enum.sort_by(& &1["id"])
    |> Enum.group_by(fn %{"id" => id} -> String.replace(id, ~r/\/\d+\z/, "") end)
  end

  @doc "Checks reference coverage and tested examples without building the search index."
  @spec check(term(), String.t(), [map()], term()) :: :ok | {:error, String.t()}
  def check(payload, version, digests, inventory) do
    case validate_entries(payload, version, digests, inventory) do
      {:ok, _entries, _by_id} -> :ok
      {:error, _problem} = error -> error
    end
  end

  @spec validate_entries(term(), String.t(), [map()], term()) ::
          {:ok, [entry()], %{String.t() => entry()}} | {:error, String.t()}
  defp validate_entries(
         %{
           "format_version" => @format_version,
           "app_version" => version,
           "sdk_version" => sdk,
           "modules" => digests,
           "entries" => entries
         },
         version,
         digests,
         %{
           "format_version" => @format_version,
           "app_version" => version,
           "sdk_version" => sdk,
           "entries" => expected
         }
       )
       when is_binary(sdk) and is_list(entries) and is_list(expected) do
    with :ok <- valid_entries(entries),
         :ok <- coverage(entries, expected),
         :ok <- match_modules(entries, digests),
         {:ok, by_id} <- index_entries(entries),
         :ok <- required_examples(by_id) do
      {:ok, entries, by_id}
    end
  end

  defp validate_entries(_payload, _version, _digests, _inventory),
    do: {:error, "Help format, version or runtime module identities do not match"}

  @spec valid_entries([term()]) :: :ok | {:error, String.t()}
  defp valid_entries(entries) do
    case Enum.find_index(entries, &(not valid_entry?(&1))) do
      nil -> :ok
      index -> {:error, "invalid Help entry at index #{index}"}
    end
  end

  @spec coverage([entry()], [map()]) :: :ok | {:error, String.t()}
  defp coverage(entries, expected) do
    actual = Enum.map(entries, &Map.take(&1, @identity_fields))

    if actual == expected do
      :ok
    else
      missing = Enum.map(expected -- actual, &identity_name/1)
      extra = Enum.map(actual -- expected, &identity_name/1)

      {:error,
       "public Help coverage mismatch (missing or changed: #{Enum.join(missing, ", ")}; unexpected: #{Enum.join(extra, ", ")})"}
    end
  end

  @spec identity_name(term()) :: String.t()
  defp identity_name(%{"id" => id}) when is_binary(id), do: id
  defp identity_name(_invalid), do: "(invalid identity)"

  @spec match_modules([entry()], [map()]) :: :ok | {:error, String.t()}
  defp match_modules(entries, digests) do
    expected =
      for %{"sources" => ["minga" | _], "kind" => kind, "origin" => origin} <- entries,
          kind != "guide",
          into: MapSet.new(),
          do: origin

    actual = Enum.map(digests, & &1["module"])

    if actual == Enum.sort(expected),
      do: :ok,
      else: {:error, "Help module coverage does not match the runtime"}
  end

  @spec index_entries([entry()]) :: {:ok, %{String.t() => entry()}} | {:error, String.t()}
  defp index_entries(entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, by_id} ->
      case index_entry(entry, by_id) do
        {:ok, _index} = result -> {:cont, result}
        {:error, _problem} = error -> {:halt, error}
      end
    end)
  end

  @spec index_entry(entry(), %{String.t() => entry()}) ::
          {:ok, %{String.t() => entry()}} | {:error, String.t()}
  defp index_entry(entry, by_id) do
    Enum.reduce_while([entry["id"] | entry["aliases"]], {:ok, by_id}, fn id, {:ok, index} ->
      if Map.has_key?(index, id),
        do: {:halt, {:error, "conflicting Help callable or alias: #{id}"}},
        else: {:cont, {:ok, Map.put(index, id, entry)}}
    end)
  end

  @spec required_examples(%{String.t() => entry()}) :: :ok | {:error, String.t()}
  defp required_examples(index) do
    case Enum.find(@required_examples, fn {id, name} ->
           not nonblank?(get_in(index, [id, "examples", name]))
         end) do
      {id, name} -> {:error, "missing Help example #{name} for #{id}"}
      nil -> :ok
    end
  end

  @spec module_names(term()) :: {:ok, [String.t()]} | :error
  defp module_names(%{"modules" => modules}) when is_list(modules) do
    names = for %{"module" => name} <- modules, do: name
    if length(names) == length(modules), do: {:ok, names}, else: :error
  end

  defp module_names(_payload), do: :error

  @spec module_name?(term()) :: boolean()
  defp module_name?(name) do
    is_binary(name) and Regex.match?(~r/\A(?:[A-Z][A-Za-z0-9_]*\.)*[A-Z][A-Za-z0-9_]*\z/, name)
  end

  @spec read_payload(term(), term(), term(), Path.t(), String.t()) ::
          {:ok, term(), term()} | :error
  defp read_payload({:ok, bytes}, {:ok, receipt}, {:ok, inventory}, _app, _version) do
    checksum = digest(bytes)

    if receipt in [checksum, checksum <> "\n"] do
      with {:ok, %{"sha256" => ^checksum} = inventory} <- JSON.decode(inventory),
           {:ok, payload} <- JSON.decode(bytes) do
        {:ok, payload, inventory}
      else
        _invalid -> :error
      end
    else
      :error
    end
  end

  defp read_payload({:error, :enoent}, {:error, :enoent}, {:error, :enoent}, app, version),
    do: derive_payload(app, version)

  defp read_payload(_json, _receipt, _inventory, _app, _version), do: :error

  @spec derive_payload(Path.t(), String.t()) :: {:ok, map(), map()} | :error
  if Mix.env() in [:dev, :test] do
    alias Minga.Help.Reference.Builder

    defp derive_payload(app, version) do
      if is_nil(System.get_env("RELEASE_ROOT")) and
           not File.dir?(Path.expand("../../releases", app)) do
        project = Code.ensure_loaded!(Minga.MixProject)
        sources = project.help_sources(Path.join(app, "ebin"), version)
        {bytes, inventory} = Builder.build!(sources, version)
        {:ok, JSON.decode!(bytes), JSON.decode!(inventory)}
      else
        :error
      end
    rescue
      _error in [ArgumentError, File.Error, Mix.Error] -> :error
    end
  else
    defp derive_payload(_app, _version), do: :error
  end

  @spec valid_entry?(term()) :: boolean()
  defp valid_entry?(entry),
    do: valid_identities?(entry) and valid_page?(entry) and valid_guide?(entry)

  @spec valid_identities?(term()) :: boolean()
  defp valid_identities?(%{
         "id" => id,
         "kind" => kind,
         "origin" => origin,
         "aliases" => aliases,
         "sources" => sources
       })
       when is_binary(id) and is_binary(origin) and is_list(aliases) do
    sources in [["minga"], ["minga_sdk"], ["minga", "minga_sdk"]] and
      valid_identity?(id, kind, origin, sources) and
      Enum.all?(aliases, &(is_binary(&1) and valid_identity?(&1, kind, origin, sources)))
  end

  defp valid_identities?(_entry), do: false

  @spec valid_page?(entry()) :: boolean()
  defp valid_page?(
         %{
           "context" => context,
           "title" => title,
           "signature" => signatures,
           "spec" => specs,
           "summary" => summary,
           "markdown" => markdown,
           "documentation" => docs,
           "examples" => examples,
           "search_phrases" => search,
           "search_shorthand" => shorthand
         } = entry
       )
       when is_binary(markdown) and is_map(examples) do
    context in ["config", "command", "extension", "reference"] and
      docs in ["available", "missing"] and
      valid_prerequisite?(context, entry["prerequisite"]) and
      nonblank?(title) and nonblank?(summary) and
      Enum.all?([signatures, specs, search, shorthand], &string_list?/1) and
      Enum.all?(examples, fn {name, source} -> nonblank?(name) and nonblank?(source) end)
  end

  defp valid_page?(_entry), do: false

  @spec valid_guide?(entry()) :: boolean()
  defp valid_guide?(%{"kind" => "guide", "guide_body" => body, "guide_headings" => headings}) do
    nonblank?(body) and is_list(headings) and Enum.all?(headings, &string_list?/1)
  end

  defp valid_guide?(entry), do: entry["kind"] != "guide"

  @spec valid_identity?(String.t(), term(), String.t(), [String.t()]) :: boolean()
  defp valid_identity?(id, "guide", origin, [origin]),
    do: String.starts_with?(id, "guide:#{origin}/") and byte_size(id) > byte_size(origin) + 7

  defp valid_identity?(id, "module", origin, _sources), do: id == origin and module_name?(origin)

  defp valid_identity?(id, kind, origin, _sources)
       when kind in ["function", "macro", "callback", "macrocallback", "type"] do
    prefix =
      case kind do
        "type" -> "t:"
        kind when kind in ["callback", "macrocallback"] -> "c:"
        _callable -> ""
      end

    module_name?(origin) and String.starts_with?(id, prefix <> origin <> ".") and
      Regex.match?(~r/\A.+\/\d+\z/u, id)
  end

  defp valid_identity?(_id, _kind, _origin, _sources), do: false

  @spec valid_prerequisite?(String.t(), term()) :: boolean()
  defp valid_prerequisite?("extension", prerequisite), do: prerequisite == @extension_prerequisite
  defp valid_prerequisite?(_context, prerequisite), do: is_nil(prerequisite)

  @spec nonblank?(term()) :: boolean()
  defp nonblank?(text), do: is_binary(text) and String.trim(text) != ""

  @spec string_list?(term()) :: boolean()
  defp string_list?(list), do: is_list(list) and Enum.all?(list, &nonblank?/1)
end
