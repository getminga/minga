defmodule Minga.Config.OnboardingExtensions do
  @moduledoc """
  Single BEAM-owned catalog of curated AI plugin and optional editor extensions offered by the `Servus.` onboarding wizard (#6172, #6177).

  Keeps exact extension IDs, OTP apps, confirmed Hex package specs, Git URLs, CLI executables, and ADR-0003 restart guidance in one place. A Hex package is offered only where a compatible Hex release is confirmed.
  """

  @type extension_id ::
          :claude_bridge
          | :minga_antigravity
          | :minga_git_extended
          | :minga_org
          | :minga_knowledge_graph
  @type group :: :ai | :extras
  @type source_kind :: :hex | :git
  @type detected_source :: :hex | :git | :path | :unknown

  @type entry :: %{
          id: extension_id(),
          wire_id: String.t(),
          group: group(),
          name: String.t(),
          description: String.t(),
          recommended?: boolean(),
          cli_name: String.t() | nil,
          app: atom(),
          hex: String.t() | nil,
          version: String.t() | nil,
          git: String.t(),
          install_guidance: String.t(),
          supported_sources_note: String.t()
        }

  @ai_catalog [
    %{
      id: :claude_bridge,
      wire_id: "claude_bridge",
      group: :ai,
      name: "Claude Code",
      description: "Use your Claude subscription through the official bridge.",
      recommended?: false,
      cli_name: "claude",
      app: :minga_claude_bridge,
      hex: "minga_claude_bridge",
      version: "~> 0.2.1",
      git: "https://github.com/getminga/minga-claude-bridge",
      install_guidance: "Install claude CLI on PATH.",
      supported_sources_note: "Available from Hex and Git."
    },
    %{
      id: :minga_antigravity,
      wire_id: "minga_antigravity",
      group: :ai,
      name: "Antigravity",
      description: "Use Antigravity through the official extension.",
      recommended?: false,
      cli_name: "agy",
      app: :minga_antigravity,
      hex: "minga_antigravity",
      version: nil,
      git: "https://github.com/getminga/minga-antigravity",
      install_guidance: "Install agy CLI on PATH.",
      supported_sources_note: "Git only until a compatible Hex release is confirmed."
    }
  ]

  @extras_catalog [
    %{
      id: :minga_git_extended,
      wire_id: "git_extended",
      group: :extras,
      name: "GitExtended",
      description: "Adds the Git status panel, staging, commits, and branch commands.",
      recommended?: true,
      cli_name: nil,
      app: :minga_git_extended,
      hex: nil,
      version: nil,
      git: "https://github.com/getminga/minga-git-extended",
      install_guidance: "",
      supported_sources_note: "Git only until a compatible Hex release is confirmed."
    },
    %{
      id: :minga_org,
      wire_id: "org_mode",
      group: :extras,
      name: "Org Mode",
      description: "Adds Org Mode outlining, headings, and task workflows.",
      recommended?: false,
      cli_name: nil,
      app: :minga_org,
      hex: nil,
      version: nil,
      git: "https://github.com/getminga/minga-org",
      install_guidance: "",
      supported_sources_note: "Git only until a compatible Hex release is confirmed."
    },
    %{
      id: :minga_knowledge_graph,
      wire_id: "knowledge_graph",
      group: :extras,
      name: "Knowledge Graph",
      description: "Adds the local knowledge graph and note-linking workspace.",
      recommended?: false,
      cli_name: nil,
      app: :minga_knowledge_graph,
      hex: nil,
      version: nil,
      git: "https://github.com/getminga/minga-knowledge-graph",
      install_guidance: "",
      supported_sources_note: "Git only until a compatible Hex release is confirmed."
    }
  ]

  @catalog @ai_catalog
  @all_catalog @ai_catalog ++ @extras_catalog

  @restart_hint "Saved for next launch"

  @doc "Returns the ordered list of curated Step 3 AI extension entries."
  @spec all() :: [entry()]
  def all, do: @catalog

  @doc "Returns the ordered list of optional Step 5 editor extension entries."
  @spec extras() :: [entry()]
  def extras, do: @extras_catalog

  @doc "Returns every curated extension entry across Steps 3 and 5."
  @spec all_catalog() :: [entry()]
  def all_catalog, do: @all_catalog

  @doc "Returns the ordered list of curated Step 3 AI extension atom IDs."
  @spec ids() :: [extension_id()]
  def ids, do: Enum.map(@catalog, & &1.id)

  @doc "Returns the ordered list of optional Step 5 editor extension atom IDs."
  @spec extras_ids() :: [extension_id()]
  def extras_ids, do: Enum.map(@extras_catalog, & &1.id)

  @doc "Looks up a curated extension entry (Step 3 or Step 5) by atom ID or wire string ID."
  @spec fetch(extension_id() | String.t()) :: {:ok, entry()} | :error
  def fetch(id) when is_atom(id) do
    case Enum.find(@all_catalog, &(&1.id == id)) do
      nil -> :error
      entry -> {:ok, entry}
    end
  end

  def fetch(wire_id) when is_binary(wire_id) do
    case Enum.find(@all_catalog, &(&1.wire_id == wire_id)) do
      nil -> :error
      entry -> {:ok, entry}
    end
  end

  @doc "Returns true only when a compatible Hex release (package and version constraint) is confirmed for `id`."
  @spec supports_hex?(extension_id()) :: boolean()
  def supports_hex?(id) do
    case fetch(id) do
      {:ok, %{hex: package, version: version}}
      when is_binary(package) and package != "" and is_binary(version) and version != "" ->
        true

      _other ->
        false
    end
  end

  @doc "Resolves the effective source kind for `id` given the user's preferred source (falling back to `:git` unless Hex is confirmed)."
  @spec effective_source(extension_id(), source_kind()) :: source_kind()
  def effective_source(id, :hex) do
    if supports_hex?(id), do: :hex, else: :git
  end

  def effective_source(_id, :git), do: :git

  @doc "Detects whether an existing `extension/2` declaration line uses `:hex`, `:git`, or `:path`."
  @spec source_of_line(String.t()) :: detected_source()
  def source_of_line(line) when is_binary(line) do
    case Code.string_to_quoted(String.trim(line)) do
      {:ok, {:extension, _meta, [_ext_id, opts]}} when is_list(opts) ->
        source_of_opts(opts)

      {:ok, {{:., _dot, [_recv, :extension]}, _meta, [_ext_id, opts]}} when is_list(opts) ->
        source_of_opts(opts)

      _other ->
        :unknown
    end
  end

  @spec source_of_opts(keyword()) :: detected_source()
  defp source_of_opts(opts) do
    cond do
      Keyword.has_key?(opts, :hex) -> :hex
      Keyword.has_key?(opts, :git) -> :git
      Keyword.has_key?(opts, :path) -> :path
      true -> :unknown
    end
  end

  @doc "Returns the ADR-0003 restart badge copy shown when an extension selection changes."
  @spec restart_hint() :: String.t()
  def restart_hint, do: @restart_hint

  @doc "Returns the confirmed Hex keyword options for `extension/2`, or `:error` if no compatible Hex release is configured."
  @spec hex_opts(extension_id()) :: {:ok, keyword()} | :error
  def hex_opts(id) do
    case fetch(id) do
      {:ok, %{hex: package, app: app, version: version}}
      when is_binary(package) and is_binary(version) ->
        {:ok, [hex: package, app: app, version: version]}

      {:ok, %{hex: package}} when is_binary(package) ->
        {:ok, [hex: package]}

      _missing ->
        :error
    end
  end

  @doc "Returns the Git keyword options for `extension/2`."
  @spec git_opts(extension_id()) :: {:ok, keyword()} | :error
  def git_opts(id) do
    case fetch(id) do
      {:ok, %{git: url}} when is_binary(url) -> {:ok, [git: url]}
      _missing -> :error
    end
  end

  @doc "Returns the default `extension/2` keyword options for the requested source kind (emitting `:hex` only when a compatible Hex release is confirmed, otherwise falling back to `:git`)."
  @spec default_opts(extension_id(), source_kind()) :: {:ok, keyword()} | :error
  def default_opts(id, :hex) do
    if supports_hex?(id) do
      hex_opts(id)
    else
      git_opts(id)
    end
  end

  def default_opts(id, :git), do: git_opts(id)

  @doc "Formats an `extension/2` declaration line targeting the given options."
  @spec format_declaration(extension_id(), keyword(), keyword()) :: String.t()
  def format_declaration(id, opts, format_opts \\ []) when is_atom(id) and is_list(opts) do
    qualified? = Keyword.get(format_opts, :qualified?, true)
    prefix = if qualified?, do: "Elixir.Minga.Config.extension", else: "extension"
    formatted_opts = Enum.map_join(opts, ", ", fn {k, v} -> "#{k}: #{inspect(v)}" end)
    "#{prefix}(:#{id}, #{formatted_opts})"
  end

  @doc "Builds the restart summary text for newly changed curated extensions, respecting ADR-0003."
  @spec restart_summary([extension_id()]) :: String.t()
  def restart_summary(added_ids) when is_list(added_ids), do: restart_summary(added_ids, [])

  @doc "Builds the restart summary text distinguishing added and removed curated extensions."
  @spec restart_summary([extension_id()], [extension_id()]) :: String.t()
  def restart_summary([], []), do: ""

  def restart_summary(added_ids, removed_ids)
      when is_list(added_ids) and is_list(removed_ids) do
    added = Enum.uniq(added_ids)
    removed = Enum.uniq(removed_ids)

    case {added, removed} do
      {[], []} ->
        ""

      {added, []} ->
        "Restart Minga (SPC q r) to activate #{format_extension_names(added)} before starting a chat from Home."

      {[], removed} ->
        "Restart Minga (SPC q r) to finish removing #{format_extension_names(removed)} before starting a chat from Home."

      {added, removed} ->
        "Restart Minga (SPC q r) to activate #{format_extension_names(added)} and finish removing #{format_extension_names(removed)} before starting a chat from Home."
    end
  end

  @spec format_extension_names([extension_id()]) :: String.t()
  defp format_extension_names(ids) do
    names =
      Enum.map(ids, fn id ->
        case fetch(id) do
          {:ok, %{name: name}} -> name
          :error -> Atom.to_string(id)
        end
      end)

    case Enum.reverse(names) do
      [single] -> single
      [second, first] -> "#{first} and #{second}"
      [last | rest_rev] -> "#{rest_rev |> Enum.reverse() |> Enum.join(", ")}, and #{last}"
    end
  end

  @doc "Builds the restart summary text distinguishing added, switched, and removed curated extensions."
  @spec restart_summary([extension_id()], [extension_id()], [extension_id()]) :: String.t()
  def restart_summary(added_ids, removed_ids, switched_ids)
      when is_list(added_ids) and is_list(removed_ids) and is_list(switched_ids) do
    added = Enum.uniq(added_ids)
    removed = Enum.uniq(removed_ids)
    switched = Enum.uniq(switched_ids)

    parts =
      []
      |> maybe_restart_part(added, "activate")
      |> maybe_restart_part(switched, "switch the source for")
      |> maybe_restart_part(removed, "finish removing")
      |> Enum.reverse()

    case parts do
      [] ->
        ""

      [single] ->
        "Restart Minga (SPC q r) to #{single} before starting a chat from Home."

      [first, second] ->
        "Restart Minga (SPC q r) to #{first} and #{second} before starting a chat from Home."

      rest ->
        "Restart Minga (SPC q r) to #{Enum.join(rest, ", ")} before starting a chat from Home."
    end
  end

  @spec maybe_restart_part([String.t()], [extension_id()], String.t()) :: [String.t()]
  defp maybe_restart_part(acc, [], _verb), do: acc

  defp maybe_restart_part(acc, ids, verb),
    do: ["#{verb} #{format_extension_names(ids)}" | acc]

  @doc "Detects whether each curated extension's CLI executable is present on `PATH`."
  @spec detect_clis((String.t() -> String.t() | nil)) :: %{extension_id() => :detected | :missing}
  def detect_clis(finder \\ &System.find_executable/1) when is_function(finder, 1) do
    Map.new(@catalog, fn entry ->
      status = if finder.(entry.cli_name) != nil, do: :detected, else: :missing
      {entry.id, status}
    end)
  end
end
