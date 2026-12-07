defmodule MingaAgent.ShellRules.Rule do
  @moduledoc """
  One trusted kind of shell command: a program and its subcommand (for example `gh pr view`), with the access it may have beyond the sandbox's defaults.

  A rule never names arguments, so `gh pr view 1` and `gh pr view 2` are the same kind. `MingaAgent.ShellRules` derives rules from commands and matches commands against them.

  A rule is stored in a session's trust map under `to_key/1` and in a project's rules file as its fields. `from_key/1` reads a key back and returns `:error` for anything that is not a rule key, such as an exact-command key.
  """

  alias MingaAgent.Tools.SandboxPolicy.Access

  @derive JSON.Encoder
  @enforce_keys [:prefix, :access]
  defstruct [:prefix, :access]

  @type t :: %__MODULE__{prefix: [String.t(), ...], access: Access.t()}

  @key_prefix "shell-rule:"

  @doc "Builds a rule from a program-and-subcommand prefix and normalized access."
  @spec new([String.t(), ...], Access.t()) :: t()
  def new([_ | _] = prefix, %Access{} = access) do
    if Enum.all?(prefix, &is_binary/1),
      do: %__MODULE__{prefix: prefix, access: access},
      else: raise(ArgumentError, "a rule prefix is a list of words")
  end

  @doc "The session trust key for this rule. Distinct from every exact-command key, which starts with `shell:`."
  @spec to_key(t()) :: String.t()
  def to_key(%__MODULE__{} = rule), do: @key_prefix <> JSON.encode!(to_map(rule))

  @doc "Reads a rule back from its trust key."
  @spec from_key(String.t()) :: {:ok, t()} | :error
  def from_key(@key_prefix <> json) do
    case JSON.decode(json) do
      {:ok, map} when is_map(map) -> from_map(map)
      _other -> :error
    end
  end

  def from_key(_key), do: :error

  @doc "The rule as plain string-keyed data, the shape the project rules file stores."
  @spec to_map(t()) :: %{String.t() => term()}
  def to_map(%__MODULE__{prefix: prefix, access: access}) do
    %{
      "prefix" => prefix,
      "network" => access.network,
      "write_paths" => access.write_paths,
      "unconfined" => access.unconfined
    }
  end

  @doc "Reads a rule from plain data. Anything malformed is `:error`, never a wider rule."
  @spec from_map(map()) :: {:ok, t()} | :error
  def from_map(%{"prefix" => [_ | _] = prefix} = map) do
    with {:ok, prefix} <- words(prefix),
         {:ok, network} <- boolean(map, "network"),
         {:ok, unconfined} <- boolean(map, "unconfined"),
         {:ok, paths} <- absolute_paths(map) do
      access =
        if unconfined,
          do: Access.unconfined(),
          else: %Access{network: network, write_paths: Enum.sort(Enum.uniq(paths))}

      {:ok, new(prefix, access)}
    else
      _invalid -> :error
    end
  end

  def from_map(_map), do: :error

  @spec words([term()]) :: {:ok, [String.t(), ...]} | :error
  defp words(prefix) do
    if Enum.all?(prefix, &(is_binary(&1) and &1 != "")), do: {:ok, prefix}, else: :error
  end

  @doc ~S'The rule in words for a card or a list, for example "`gh pr view` with network".'
  @spec describe(t(), String.t() | nil) :: String.t()
  def describe(%__MODULE__{prefix: prefix, access: access}, home \\ nil) do
    case Access.describe(access, home) do
      "" -> "`" <> Enum.join(prefix, " ") <> "`"
      words -> "`" <> Enum.join(prefix, " ") <> "` " <> words
    end
  end

  @spec boolean(map(), String.t()) :: {:ok, boolean()} | :error
  defp boolean(map, key) do
    case Map.get(map, key, false) do
      value when is_boolean(value) -> {:ok, value}
      _other -> :error
    end
  end

  # A stored rule names only absolute paths; a relative one would mean a different directory in each session.
  @spec absolute_paths(map()) :: {:ok, [String.t()]} | :error
  defp absolute_paths(map) do
    case Map.get(map, "write_paths", []) do
      paths when is_list(paths) ->
        if Enum.all?(paths, &(is_binary(&1) and String.starts_with?(&1, "/"))),
          do: {:ok, paths},
          else: :error

      _other ->
        :error
    end
  end
end
