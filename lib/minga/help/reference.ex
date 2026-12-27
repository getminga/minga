defmodule Minga.Help.Reference do
  @moduledoc """
  The read-only reference for supported operations in this Minga build.

  Lookups accept fully qualified callable names, such as `Minga.API.content/0`.
  Default arities resolve to the same entry as their full definition.
  """

  @modules [Minga.API, Minga.Config]
  @format_version 1
  @required [
    {"Minga.Config.command/3", "Minga.Config.command/3", "macro"},
    {"Minga.Config.bind/4", "Minga.Config.bind/4", "function"},
    {"Minga.Config.bind/5", "Minga.Config.bind/5", "function"},
    {"Minga.API.content/0", "Minga.API.content/1", "function"},
    {"Minga.API.content/1", "Minga.API.content/1", "function"},
    {"Minga.API.message/1", "Minga.API.message/2", "function"},
    {"Minga.API.message/2", "Minga.API.message/2", "function"},
    {"Minga.API.cursor/0", "Minga.API.cursor/1", "function"},
    {"Minga.API.cursor/1", "Minga.API.cursor/1", "function"},
    {"Minga.API.move_to/2", "Minga.API.move_to/3", "function"},
    {"Minga.API.move_to/3", "Minga.API.move_to/3", "function"},
    {"Minga.API.open/1", "Minga.API.open/2", "function"},
    {"Minga.API.open/2", "Minga.API.open/2", "function"}
  ]

  @enforce_keys [:entries, :by_id]
  defstruct [:entries, :by_id]

  @type entry :: %{
          required(String.t()) => term()
        }

  @opaque t :: %__MODULE__{entries: [entry()], by_id: %{String.t() => entry()}}

  @doc "Loads the reference for the running version."
  @spec load() :: {:ok, t()} | {:error, :reference_unavailable}
  def load do
    app = Application.app_dir(:minga)
    ebin = Application.app_dir(:minga, "ebin")
    version = :minga |> Application.spec(:vsn) |> to_string()
    json = File.read(Application.app_dir(:minga, "priv/help-reference.json"))
    receipt = File.read(Application.app_dir(:minga, "help-reference.sha256"))

    with {:ok, digests} <- module_digests(ebin),
         {:ok, payload} <- read_payload(json, receipt, app, ebin, version) do
      validate(payload, version, digests)
    else
      _ -> {:error, :reference_unavailable}
    end
  end

  @doc "Lists supported definitions in stable ID order."
  @spec entries(t()) :: [entry()]
  def entries(%__MODULE__{entries: entries}), do: entries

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
  def validate(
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
        {:ok, %__MODULE__{entries: entries, by_id: by_id}}
      else
        {:error, :reference_unavailable}
      end
    else
      {:error, :reference_unavailable}
    end
  end

  def validate(_payload, _version, _digests), do: {:error, :reference_unavailable}

  @spec read_payload(term(), term(), Path.t(), Path.t(), String.t()) ::
          {:ok, term()} | {:error, term()} | :error
  defp read_payload({:ok, bytes}, {:ok, receipt}, _app, _ebin, _version) do
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    if receipt == digest or receipt == digest <> "\n", do: JSON.decode(bytes), else: :error
  end

  defp read_payload({:error, :enoent}, {:error, :enoent}, app, ebin, version),
    do: derive_payload(app, ebin, version)

  defp read_payload(_json, _receipt, _app, _ebin, _version), do: :error

  @spec derive_payload(Path.t(), Path.t(), String.t()) ::
          {:ok, term()} | {:error, term()} | :error
  if Mix.env() in [:dev, :test] do
    alias Minga.Help.Reference.Builder

    defp derive_payload(app, ebin, version) do
      # A packaged test/dev build must also use its receipt.
      # Mix's release launcher exports RELEASE_ROOT and a release tree has releases/ at its root.
      if is_nil(System.get_env("RELEASE_ROOT")) and
           not File.dir?(Path.expand("../../releases", app)) do
        ebin |> Builder.build!(version) |> JSON.decode()
      else
        :error
      end
    rescue
      _error in [ArgumentError, File.Error] -> :error
    end
  else
    defp derive_payload(_app, _ebin, _version), do: :error
  end

  @spec valid_entry?(term()) :: boolean()
  defp valid_entry?(%{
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
       })
       when origin in ["Minga.API", "Minga.Config"] and kind in ["function", "macro"] and
              context in ["command", "config"] and is_list(aliases) and is_map(examples) do
    callable = &valid_callable?(&1, origin)

    callable.(id) and Enum.all?(aliases, callable) and aliases == Enum.sort(aliases) and
      Enum.all?([summary, markdown], &nonblank?/1) and
      Enum.all?([signature, specs, search], &string_list?/1) and
      Enum.all?(examples, fn {name, source} -> nonblank?(name) and nonblank?(source) end)
  end

  defp valid_entry?(_entry), do: false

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
      nonblank?(get_in(index, ["Minga.Config.command/3", "examples", "count_nonblank"]))
  end
end
