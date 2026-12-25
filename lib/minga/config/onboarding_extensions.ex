defmodule Minga.Config.OnboardingExtensions do
  @moduledoc """
  Single BEAM-owned catalog of curated AI plugin extensions offered by the `Servus.` onboarding wizard (#6172).

  Keeps exact extension IDs, OTP apps, confirmed Hex package specs, Git URLs, CLI executables, and ADR-0003 restart guidance in one place. A Hex package is offered only where a compatible Hex release is confirmed.
  """

  @type extension_id :: :claude_bridge | :minga_antigravity
  @type source_kind :: :hex | :git

  @type entry :: %{
          id: extension_id(),
          wire_id: String.t(),
          name: String.t(),
          description: String.t(),
          cli_name: String.t(),
          app: atom(),
          hex: String.t() | nil,
          version: String.t() | nil,
          git: String.t(),
          install_guidance: String.t()
        }

  @catalog [
    %{
      id: :claude_bridge,
      wire_id: "claude_bridge",
      name: "Claude Code",
      description: "Use your Claude subscription through the official bridge.",
      cli_name: "claude",
      app: :minga_claude_bridge,
      hex: "minga_claude_bridge",
      version: "~> 0.1",
      git: "https://github.com/getminga/minga-claude-bridge",
      install_guidance: "Install the claude CLI and ensure it is on PATH."
    },
    %{
      id: :minga_antigravity,
      wire_id: "minga_antigravity",
      name: "Antigravity",
      description: "Use Antigravity through the official extension.",
      cli_name: "agy",
      app: :minga_antigravity,
      hex: "minga_antigravity",
      version: nil,
      git: "https://github.com/getminga/minga-antigravity",
      install_guidance: "Install the agy CLI and ensure it is on PATH."
    }
  ]

  @restart_hint "Saved for next launch"

  @doc "Returns the ordered list of curated Step 3 AI extension entries."
  @spec all() :: [entry()]
  def all, do: @catalog

  @doc "Returns the ordered list of curated Step 3 AI extension atom IDs."
  @spec ids() :: [extension_id()]
  def ids, do: Enum.map(@catalog, & &1.id)

  @doc "Looks up a curated extension entry by atom ID or wire string ID."
  @spec fetch(extension_id() | String.t()) :: {:ok, entry()} | :error
  def fetch(id) when is_atom(id) do
    case Enum.find(@catalog, &(&1.id == id)) do
      nil -> :error
      entry -> {:ok, entry}
    end
  end

  def fetch(wire_id) when is_binary(wire_id) do
    case Enum.find(@catalog, &(&1.wire_id == wire_id)) do
      nil -> :error
      entry -> {:ok, entry}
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

  @doc "Returns the default `extension/2` keyword options for the requested source kind (falling back to Git when Hex is unavailable)."
  @spec default_opts(extension_id(), source_kind()) :: {:ok, keyword()} | :error
  def default_opts(id, :hex) do
    case hex_opts(id) do
      {:ok, opts} -> {:ok, opts}
      :error -> git_opts(id)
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
        "Restart Minga to activate #{format_extension_names(added)} before starting a chat from Home."

      {[], removed} ->
        "Restart Minga to finish removing #{format_extension_names(removed)} before starting a chat from Home."

      {added, removed} ->
        "Restart Minga to activate #{format_extension_names(added)} and finish removing #{format_extension_names(removed)} before starting a chat from Home."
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

  @doc "Detects whether each curated extension's CLI executable is present on `PATH`."
  @spec detect_clis((String.t() -> String.t() | nil)) :: %{extension_id() => :detected | :missing}
  def detect_clis(finder \\ &System.find_executable/1) when is_function(finder, 1) do
    Map.new(@catalog, fn entry ->
      status = if finder.(entry.cli_name) != nil, do: :detected, else: :missing
      {entry.id, status}
    end)
  end
end
