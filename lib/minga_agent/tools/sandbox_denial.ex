defmodule MingaAgent.Tools.SandboxDenial do
  @moduledoc """
  Tells a command that the sandbox probably blocked apart from one that simply failed.

  Neither backend reports a denial out of band: a blocked network call or write just makes the program fail with an ordinary error message. So this module reads the evidence that is actually available (a nonzero exit, the policy that was in force, and the operating system's own error text in the output) and reports a *suspected* denial with that evidence. It never claims certainty it does not have, and it never reports a denial for something the policy allowed. A command that exits 0, or whose failure text matches nothing below, is an ordinary failure.

  When the backend itself refuses to start (`bwrap: ...`), the command never ran, which `backend_failure?/2` detects from the backend's own error prefix.

  Nothing here rolls anything back. `notice/1` says so explicitly, because a command that wrote files before it hit the denial leaves those files in place.
  """

  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxPolicy

  @type kind :: :network | :filesystem
  @type t :: %__MODULE__{kind: kind(), evidence: String.t(), exit_code: non_neg_integer()}

  @enforce_keys [:kind, :evidence, :exit_code]
  defstruct [:kind, :evidence, :exit_code]

  @network_markers [
    "Network is unreachable",
    "Could not resolve host",
    "Temporary failure in name resolution",
    "Name or service not known",
    "nodename nor servname provided",
    "Network is down",
    ":nxdomain",
    "Failed to connect",
    "Couldn't connect",
    "Could not connect",
    "Connection refused",
    "ECONNREFUSED",
    "ENETUNREACH",
    ":econnrefused",
    ":enetunreach"
  ]

  # A program that could not listen on a localhost port. Mix (Elixir 1.18+) takes its compile lock and runs its
  # event channel over a loopback TCP socket, so a refused bind stops `mix compile`.
  @local_binding_markers [
    "failed to acquire filesystem lock using TCP",
    "failed to subscribe to Mix events using TCP",
    "bind: Operation not permitted",
    "listen EPERM"
  ]

  # The way out the notice offers, as Claude Code's `dangerouslyDisableSandbox` retry and Codex's escalation request do:
  # the model asks for the access with the shell tool's arguments, and the user approves it first.
  @network_rerun "To run it with network access, call shell again with the same command, network: true and a one-line reason; the user is asked to approve it first."
  @filesystem_rerun "If it needs to write a path outside the project, call shell again with the same command, write_paths naming those paths (or unconfined: true if that is not enough) and a one-line reason; the user is asked to approve it first."

  @filesystem_markers [
    "Read-only file system",
    "Operation not permitted",
    "EROFS",
    "EPERM",
    ":erofs",
    ":eperm",
    ":eacces"
  ]

  @doc """
  Classifies a finished command. Returns a `t()` when the output shows the sandbox probably blocked an operation the policy withholds, or `nil` for an ordinary result.
  """
  @spec classify(SandboxPolicy.t(), integer(), String.t()) :: t() | nil
  def classify(%SandboxPolicy{}, 0, _output), do: nil

  def classify(%SandboxPolicy{} = policy, exit_code, output)
      when is_integer(exit_code) and is_binary(output) do
    network =
      cond do
        policy.allow_network -> nil
        SandboxPolicy.local_binding?(policy) -> find_marker(output, @network_markers)
        true -> find_marker(output, @network_markers ++ @local_binding_markers)
      end

    filesystem = find_marker(output, @filesystem_markers) || hidden_path(policy, output)

    case {network, filesystem} do
      {marker, _filesystem} when is_binary(marker) ->
        %__MODULE__{kind: :network, evidence: marker, exit_code: exit_code}

      {nil, marker} when is_binary(marker) ->
        %__MODULE__{kind: :filesystem, evidence: marker, exit_code: exit_code}

      {nil, nil} ->
        nil
    end
  end

  # Reads are allowed everywhere by default, so the only paths the sandbox hides are the policy's `deny_read` paths
  # that no `allow_read` entry re-opens.
  # Bubblewrap replaces a hidden file with an empty one and a hidden directory with an empty directory,
  # so the command usually sees "No such file or directory" or an empty listing, exactly like a mistyped path.
  # A path that exists on the host and is covered by `deny_read` was hidden by the sandbox.
  @spec hidden_path(SandboxPolicy.t(), String.t()) :: String.t() | nil
  defp hidden_path(policy, output) do
    output
    |> String.split("\n")
    |> Enum.filter(&String.contains?(&1, "No such file or directory"))
    |> Enum.flat_map(&Regex.scan(~r{/[^\s:'"`]+}, &1))
    |> Enum.map(fn [path] -> path end)
    |> Enum.find(&hidden_by_policy?(policy, &1))
    |> case do
      nil -> nil
      path -> "#{path}: not visible inside the sandbox"
    end
  end

  @spec hidden_by_policy?(SandboxPolicy.t(), String.t()) :: boolean()
  defp hidden_by_policy?(policy, path) do
    host_path = SandboxPolicy.canonical_path(path)

    Enum.any?(policy.deny_read, &within?(host_path, &1)) and
      not Enum.any?(policy.allow_read, &within?(host_path, &1)) and File.exists?(host_path)
  end

  @spec within?(String.t(), String.t()) :: boolean()
  defp within?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  @doc """
  Appends the sandbox notice to the failure text of a tool that ran a confined command (`find`, `grep`, a Git tool) when the text shows the sandbox probably blocked something. Returns `output` unchanged for no policy, a sandbox that was not around the command, or an ordinary failure.

  `status` is the command's exit status, or any nonzero integer when only the failure text is known (a Git tool reports a message, not a status).
  """
  @spec annotate(SandboxPolicy.t() | nil, integer(), String.t(), keyword()) :: String.t()
  def annotate(policy, status, output, resolver_opts \\ [])

  def annotate(nil, _status, output, _resolver_opts), do: output

  def annotate(%SandboxPolicy{} = policy, status, output, resolver_opts) do
    denial = if SandboxResolver.sandboxed?(resolver_opts), do: classify(policy, status, output)

    case denial do
      %__MODULE__{} -> output <> "\n" <> notice(denial)
      nil -> output
    end
  end

  @doc "True when the backend itself failed to set up the sandbox, so the command never ran."
  @spec backend_failure?(integer(), String.t()) :: boolean()
  def backend_failure?(exit_code, output) when is_integer(exit_code) and exit_code != 0 do
    String.starts_with?(output, ["bwrap: ", "sandbox-exec: "])
  end

  def backend_failure?(_exit_code, _output), do: false

  @doc "The line appended to command output when a denial is suspected."
  @spec notice(t()) :: String.t()
  def notice(%__MODULE__{kind: :network, evidence: evidence})
      when evidence in @local_binding_markers do
    "[sandbox: this command exited nonzero and its output shows #{inspect(evidence)}. It probably tried to listen on a localhost port, which the sandbox refuses while network access is off. Set :agent_sandbox_allow_local_binding to let commands listen on localhost; they still cannot connect to anything there. If it was creating a Unix socket, list its path in :agent_sandbox_allow_unix_sockets instead. Anything the command did before that point was kept; nothing was rolled back. #{@network_rerun}]"
  end

  def notice(%__MODULE__{kind: :network, evidence: evidence}) do
    "[sandbox: this command exited nonzero and its output shows #{inspect(evidence)}. Network access is off for agent commands, so the sandbox may have blocked it. Anything the command did before that point was kept; nothing was rolled back. #{@network_rerun}]"
  end

  def notice(%__MODULE__{kind: :filesystem, evidence: evidence}) do
    "[sandbox: this command exited nonzero and its output shows #{inspect(evidence)}. It may have tried to write outside the project and its temporary directory, to read a path your sandbox settings deny, or to open a Unix socket, which the sandbox refuses unless your sandbox settings allow it. A path the sandbox denied was not modified. Anything the command did before that point was kept; nothing was rolled back. #{@filesystem_rerun}]"
  end

  @doc """
  The kind of denial a finished command's text reports, read back from the notice `notice/1` wrote, or nil when it reports none. The Session uses it to say, on the card for the rerun, that the sandbox blocked the command.
  """
  @spec reported_kind(String.t()) :: kind() | nil
  def reported_kind(text) when is_binary(text) do
    cond do
      String.contains?(text, @network_rerun) -> :network
      String.contains?(text, @filesystem_rerun) -> :filesystem
      true -> nil
    end
  end

  @doc "The message returned when the backend failed to start the command."
  @spec backend_failure_message(String.t()) :: String.t()
  def backend_failure_message(output) do
    "Command not run: the sandbox backend failed to start it (#{String.trim(output)}). The command was not executed unconfined."
  end

  @spec find_marker(String.t(), [String.t()]) :: String.t() | nil
  defp find_marker(output, markers), do: Enum.find(markers, &String.contains?(output, &1))
end
