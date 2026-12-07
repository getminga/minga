defmodule MingaAgent.Tools.SandboxPolicy.Access do
  @moduledoc """
  The access one shell command asks for beyond the sandbox's defaults.

  The defaults (read most of the machine, write the project and the temporary directory, no network) need no request. A command asks for more through the `shell` tool's arguments, as Claude Code's `dangerouslyDisableSandbox` and Codex's escalation request do:

    * `network: true` lets the command reach the network.
    * `write_paths` names paths outside the writable ones the command may write. They use the sandbox settings' prefixes: `/absolute`, `~/home-relative` and `./project-relative` (a bare relative path means the project). Wildcards are refused.
    * `unconfined: true` runs the command without the sandbox at all.
    * `reason` is the one line the approval card shows for why.

  `MingaAgent.Tools.SandboxPolicy.widen/2` maps an access onto the policy for that one command. `covers?/2` says whether one access is no wider than another, which is how a trust rule is matched. This module is pure.
  """

  @derive JSON.Encoder
  defstruct network: false, write_paths: [], unconfined: false

  @type t :: %__MODULE__{
          network: boolean(),
          write_paths: [String.t()],
          unconfined: boolean()
        }

  @typedoc "A request read from the tool's arguments: the access and the model's one-line reason."
  @type request :: {t(), String.t()}

  @max_reason_bytes 300

  @doc "The access of a command that stays inside the sandbox's defaults."
  @spec default() :: t()
  def default, do: %__MODULE__{}

  @doc "Access for a command that runs without the sandbox, whatever it asked for."
  @spec unconfined() :: t()
  def unconfined, do: %__MODULE__{unconfined: true}

  @doc """
  Reads the requested access from `shell` arguments (string keys).

  Missing arguments mean the defaults. A value of the wrong type is refused with a message for the model rather than ignored, because silently dropping `network: "yes"` would run the command with less access than it asked for and fail in a confusing way. Paths are returned as written; `normalize/3` resolves them.
  """
  @spec from_args(map()) :: {:ok, request()} | {:error, String.t()}
  def from_args(args) when is_map(args) do
    with {:ok, network} <- flag(args, "network"),
         {:ok, unconfined} <- flag(args, "unconfined"),
         {:ok, paths} <- paths(args),
         {:ok, reason} <- reason(args) do
      {:ok, {%__MODULE__{network: network, unconfined: unconfined, write_paths: paths}, reason}}
    end
  end

  @doc "True when the access is the sandbox's defaults, so the command needs nothing beyond them."
  @spec default?(t()) :: boolean()
  def default?(%__MODULE__{network: false, write_paths: [], unconfined: false}), do: true
  def default?(%__MODULE__{}), do: false

  @doc """
  Resolves `write_paths` against `workspace` and `home` with the sandbox settings' prefixes, through symlinks, sorted and without duplicates. Unconfined access keeps no paths and no network flag, because it already allows both.
  """
  @spec normalize(t(), String.t(), String.t() | nil) :: t()
  def normalize(%__MODULE__{unconfined: true}, _workspace, _home), do: unconfined()

  def normalize(%__MODULE__{} = access, workspace, home) when is_binary(workspace) do
    paths =
      access.write_paths
      |> MingaAgent.Tools.SandboxPolicy.resolve_setting_paths(home, workspace)
      |> Enum.sort()

    %{access | write_paths: paths}
  end

  @doc """
  True when `granted` allows everything `requested` asks for.

  Unconfined covers everything. Network is covered by network. A write path is covered by a granted path that is the same or a directory above it. Both sides must be normalized.
  """
  @spec covers?(t(), t()) :: boolean()
  def covers?(%__MODULE__{unconfined: true}, %__MODULE__{}), do: true
  def covers?(%__MODULE__{}, %__MODULE__{unconfined: true}), do: false

  def covers?(%__MODULE__{} = granted, %__MODULE__{} = requested) do
    (granted.network or not requested.network) and
      Enum.all?(requested.write_paths, fn path ->
        Enum.any?(granted.write_paths, &within?(path, &1))
      end)
  end

  @doc """
  The access in words, for a card or a rule: "with network", "writing /a and ~/b", "without the sandbox". Empty for the defaults.

  `home` shortens paths under the home directory to `~/...` so the card stays readable; the rule itself keeps the absolute path.
  """
  @spec describe(t(), String.t() | nil) :: String.t()
  def describe(access, home \\ nil)
  def describe(%__MODULE__{unconfined: true}, _home), do: "without the sandbox"

  def describe(%__MODULE__{} = access, home) do
    [
      if(access.network, do: "network"),
      if(access.write_paths != [],
        do: "writing " <> join_words(Enum.map(access.write_paths, &shorten(&1, home)))
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> ""
      ["network"] -> "with network"
      ["network", writes] -> "with network and " <> writes
      [writes] -> writes
    end
  end

  @doc """
  The lines an approval card shows for what the command needs, one per kind of access, for example `["Network access", "Write ~/Downloads"]`. Empty for the defaults.
  """
  @spec needs(t(), String.t() | nil) :: [String.t()]
  def needs(%__MODULE__{unconfined: true}, _home),
    do: ["Runs without the sandbox: it can read, write and reach anything you can"]

  def needs(%__MODULE__{} = access, home) do
    network = if access.network, do: ["Network access"], else: []
    network ++ Enum.map(access.write_paths, &("Write " <> shorten(&1, home)))
  end

  @spec flag(map(), String.t()) :: {:ok, boolean()} | {:error, String.t()}
  defp flag(args, key) do
    case Map.get(args, key) do
      nil -> {:ok, false}
      value when is_boolean(value) -> {:ok, value}
      _other -> {:error, "#{key} must be true or false."}
    end
  end

  @spec paths(map()) :: {:ok, [String.t()]} | {:error, String.t()}
  defp paths(args) do
    case Map.get(args, "write_paths") do
      nil ->
        {:ok, []}

      list when is_list(list) ->
        cond do
          not Enum.all?(list, &(is_binary(&1) and String.trim(&1) != "")) ->
            {:error, "write_paths must be a list of paths."}

          Enum.any?(list, &wildcard?/1) ->
            {:error,
             "write_paths cannot use wildcards; name the file or directory (a trailing /** means the directory)."}

          true ->
            {:ok, list}
        end

      _other ->
        {:error, "write_paths must be a list of paths."}
    end
  end

  @spec wildcard?(String.t()) :: boolean()
  defp wildcard?(path) do
    path |> String.trim() |> String.trim_trailing("/**") |> String.contains?(["*", "?", "[", "{"])
  end

  @spec reason(map()) :: {:ok, String.t()} | {:error, String.t()}
  defp reason(args) do
    case Map.get(args, "reason") do
      nil -> {:ok, ""}
      text when is_binary(text) -> {:ok, text |> first_line() |> limit()}
      _other -> {:error, "reason must be a string."}
    end
  end

  @spec first_line(String.t()) :: String.t()
  defp first_line(text), do: text |> String.trim() |> String.split(["\r\n", "\n", "\r"]) |> hd()

  @spec limit(String.t()) :: String.t()
  defp limit(text) when byte_size(text) <= @max_reason_bytes, do: text
  defp limit(text), do: String.slice(text, 0, 200) <> "…"

  @spec within?(String.t(), String.t()) :: boolean()
  defp within?(path, root),
    do: path == root or root == "/" or String.starts_with?(path, root <> "/")

  @spec shorten(String.t(), String.t() | nil) :: String.t()
  defp shorten(path, home) when is_binary(home) do
    cond do
      path == home -> "~"
      String.starts_with?(path, home <> "/") -> "~" <> String.trim_leading(path, home)
      true -> path
    end
  end

  defp shorten(path, nil), do: path

  @spec join_words([String.t()]) :: String.t()
  defp join_words([one]), do: one
  defp join_words(words), do: Enum.join(Enum.drop(words, -1), ", ") <> " and " <> List.last(words)
end
