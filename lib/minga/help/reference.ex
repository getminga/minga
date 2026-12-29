defmodule Minga.Help.Reference do
  @moduledoc """
  The read-only reference for supported operations in this Minga build.

  Lookups accept fully qualified callable names, such as `Minga.API.content/0`.
  Default arities resolve to the same entry as their full definition.
  """

  alias Minga.Help.Search.Index

  # These names identify contributing BEAMs. Loading the reference never calls those modules.
  @sources [
    {"Minga.API", "command"},
    {"Minga.Config", "config"},
    {"Minga.Extension.Editor", "extension"},
    {"MingaEditor.Extension.Picker", "extension"}
  ]
  @modules Enum.map(@sources, fn {name, _context} -> Module.concat([name]) end)
  @contexts Map.new(@sources)
  @format_version 2
  @extension_prerequisite "Restart Minga to install or change extension code"
  @required [
    {"Minga.Config.command/3", "Minga.Config.command/3", "macro"},
    {"Minga.Config.bind/4", "Minga.Config.bind/4", "function"},
    {"Minga.Config.bind/5", "Minga.Config.bind/5", "function"},
    {"Minga.API.content/0", "Minga.API.content/1", "function"},
    {"Minga.API.content/1", "Minga.API.content/1", "function"},
    {"Minga.API.findings/3", "Minga.API.findings/3", "function"},
    {"Minga.API.message/1", "Minga.API.message/2", "function"},
    {"Minga.API.message/2", "Minga.API.message/2", "function"},
    {"Minga.API.cursor/0", "Minga.API.cursor/1", "function"},
    {"Minga.API.cursor/1", "Minga.API.cursor/1", "function"},
    {"Minga.API.move_to/2", "Minga.API.move_to/3", "function"},
    {"Minga.API.move_to/3", "Minga.API.move_to/3", "function"},
    {"Minga.API.open/1", "Minga.API.open/2", "function"},
    {"Minga.API.open/2", "Minga.API.open/2", "function"},
    {"Minga.Extension.Editor.command/3", "Minga.Extension.Editor.command/3", "macro"},
    {"MingaEditor.Extension.Picker.open/3", "MingaEditor.Extension.Picker.open/3", "function"}
  ]

  @required_examples [
    {"Minga.Config.command/3", "count_nonblank"},
    {"Minga.API.findings/3", "unfinished_comments"},
    {"Minga.Extension.Editor.command/3", "declare_command"},
    {"MingaEditor.Extension.Picker.open/3", "pick_note_file"}
  ]

  @enforce_keys [:build, :entries, :by_id, :searchable]
  defstruct [:build, :entries, :by_id, :searchable]

  @type entry :: %{
          required(String.t()) => term()
        }

  @opaque t :: %__MODULE__{
            build: String.t(),
            entries: [entry()],
            by_id: %{String.t() => entry()},
            searchable: [Index.document()]
          }

  @doc "Loads the reference for the running version."
  @spec load() :: {:ok, t()} | {:error, :reference_unavailable}
  def load do
    app = Application.app_dir(:minga)
    ebin = Path.join(app, "ebin")
    version = :minga |> Application.spec(:vsn) |> to_string()
    json = File.read(Application.app_dir(:minga, "priv/help-reference.json"))
    receipt = File.read(Application.app_dir(:minga, "help-reference.sha256"))

    with {:ok, digests} <- module_digests(ebin),
         {:ok, payload} <- read_payload(json, receipt, app, version, digests) do
      validate(payload, version, digests)
    else
      _ -> {:error, :reference_unavailable}
    end
  end

  @doc "Returns the build that supplied this reference."
  @spec build(t()) :: String.t()
  def build(%__MODULE__{build: build}), do: build

  @doc "Lists supported definitions in stable ID order."
  @spec entries(t()) :: [entry()]
  def entries(%__MODULE__{entries: entries}), do: entries

  @doc "Returns the normalized documents for local search."
  @spec search_entries(t()) :: [Index.document()]
  def search_entries(%__MODULE__{searchable: searchable}), do: searchable

  @doc "Resolves a supported callable ID to its definition."
  @spec lookup(t(), String.t()) :: {:ok, entry()} | :not_found
  def lookup(%__MODULE__{by_id: by_id}, id) when is_binary(id) do
    case Map.fetch(by_id, id) do
      {:ok, entry} -> {:ok, entry}
      :error -> :not_found
    end
  end

  @doc "Returns the modules that contribute supported entries."
  @spec modules() :: [module()]
  def modules, do: @modules

  @doc "Returns the serialized reference format version."
  @spec format_version() :: pos_integer()
  def format_version, do: @format_version

  @doc "Returns the restart requirement shared by extension entries."
  @spec extension_prerequisite() :: String.t()
  def extension_prerequisite, do: @extension_prerequisite

  @doc "Reads the code identities of the contributing BEAM files."
  @spec module_digests(Path.t()) :: {:ok, [map()]} | {:error, :reference_unavailable}
  def module_digests(ebin) do
    Enum.reduce_while(Enum.reverse(@modules), {:ok, []}, fn module, {:ok, digests} ->
      path = Path.join(ebin, "#{module}.beam")

      case :beam_lib.md5(String.to_charlist(path)) do
        {:ok, {^module, digest}} ->
          entry = %{"module" => inspect(module), "digest" => Base.encode16(digest, case: :lower)}
          {:cont, {:ok, [entry | digests]}}

        _error ->
          {:halt, {:error, :reference_unavailable}}
      end
    end)
  end

  @doc "Validates the payload against the application version and contributing code identities."
  @spec validate(term(), String.t(), [map()]) :: {:ok, t()} | {:error, :reference_unavailable}
  def validate(payload, version, digests) do
    with {:ok, entries, by_id} <- validated_entries(payload, version, digests) do
      {:ok,
       %__MODULE__{
         build: version,
         entries: entries,
         by_id: by_id,
         searchable: Index.build(entries)
       }}
    end
  end

  @doc "Checks the release payload without building the runtime search index."
  @spec valid_payload?(term(), String.t(), [map()]) :: boolean()
  def valid_payload?(payload, version, digests),
    do: match?({:ok, _, _}, validated_entries(payload, version, digests))

  @spec validated_entries(term(), String.t(), [map()]) ::
          {:ok, [entry()], %{String.t() => entry()}} | {:error, :reference_unavailable}
  defp validated_entries(
         %{
           "format_version" => @format_version,
           "app_version" => version,
           "modules" => digests,
           "entries" => entries
         },
         version,
         digests
       )
       when is_list(entries) do
    if Enum.all?(entries, &valid_entry?/1) do
      index = for entry <- entries, id <- [entry["id"] | entry["aliases"]], do: {id, entry}
      by_id = Map.new(index)
      ids = Enum.map(entries, & &1["id"])

      if length(index) == map_size(by_id) and ids == Enum.sort(ids) and required_entries?(by_id) do
        {:ok, entries, by_id}
      else
        {:error, :reference_unavailable}
      end
    else
      {:error, :reference_unavailable}
    end
  end

  defp validated_entries(_payload, _version, _digests), do: {:error, :reference_unavailable}

  @spec read_payload(term(), term(), Path.t(), String.t(), [map()]) ::
          {:ok, term()} | {:error, term()} | :error
  defp read_payload({:ok, bytes}, {:ok, receipt}, _app, _version, _digests) do
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    if receipt == digest or receipt == digest <> "\n", do: JSON.decode(bytes), else: :error
  end

  defp read_payload({:error, :enoent}, {:error, :enoent}, app, version, digests),
    do: derive_payload(app, version, digests)

  defp read_payload(_json, _receipt, _app, _version, _digests), do: :error

  @spec derive_payload(Path.t(), String.t(), [map()]) :: {:ok, map()} | :error
  if Mix.env() in [:dev, :test] do
    alias Minga.Help.Reference.Builder

    defp derive_payload(app, version, digests) do
      # A packaged test/dev build must also use its receipt.
      # Mix's release launcher exports RELEASE_ROOT and a release tree has releases/ at its root.
      if is_nil(System.get_env("RELEASE_ROOT")) and
           not File.dir?(Path.expand("../../releases", app)) do
        {:ok, Builder.payload!(Path.join(app, "ebin"), version, digests)}
      else
        :error
      end
    rescue
      _error in [ArgumentError, File.Error] -> :error
    end
  else
    defp derive_payload(_app, _version, _digests), do: :error
  end

  @spec valid_entry?(term()) :: boolean()
  defp valid_entry?(
         %{
           "id" => id,
           "kind" => kind,
           "aliases" => aliases,
           "context" => context,
           "signature" => [_ | _] = signature,
           "spec" => specs,
           "summary" => summary,
           "markdown" => markdown,
           "origin" => origin,
           "examples" => examples,
           "search_phrases" => search
         } = entry
       )
       when kind in ["function", "macro"] and is_binary(context) and is_list(aliases) and
              is_map(examples) do
    callable = &valid_callable?(&1, origin)
    shorthand = Map.get(entry, "search_shorthand", [])

    @contexts[origin] == context and valid_prerequisite?(context, entry["prerequisite"]) and
      callable.(id) and Enum.all?(aliases, callable) and aliases == Enum.sort(aliases) and
      Enum.all?([summary, markdown], &nonblank?/1) and
      Enum.all?([signature, specs, search, shorthand], &string_list?/1) and
      Enum.all?(examples, fn {name, source} -> nonblank?(name) and nonblank?(source) end)
  end

  defp valid_entry?(_entry), do: false

  @spec valid_prerequisite?(String.t(), term()) :: boolean()
  defp valid_prerequisite?("extension", prerequisite), do: prerequisite == @extension_prerequisite
  defp valid_prerequisite?(_context, prerequisite), do: is_nil(prerequisite)

  @spec valid_callable?(term(), String.t()) :: boolean()
  defp valid_callable?(id, origin) when is_binary(id) do
    String.starts_with?(id, origin <> ".") and Regex.match?(~r/\A[^\/]+\/[0-9]+\z/u, id)
  end

  defp valid_callable?(_id, _origin), do: false

  @spec nonblank?(term()) :: boolean()
  defp nonblank?(text), do: is_binary(text) and String.trim(text) != ""

  @spec string_list?(term()) :: boolean()
  defp string_list?(list), do: is_list(list) and Enum.all?(list, &nonblank?/1)

  @spec required_entries?(%{String.t() => entry()}) :: boolean()
  defp required_entries?(index) do
    Enum.all?(@required, fn {callable, id, kind} ->
      match?(%{"id" => ^id, "kind" => ^kind}, index[callable])
    end) and
      Enum.all?(@required_examples, fn {id, name} ->
        nonblank?(get_in(index, [id, "examples", name]))
      end)
  end
end
