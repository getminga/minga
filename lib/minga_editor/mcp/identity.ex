defmodule MingaEditor.MCP.Identity do
  @moduledoc """
  Runtime identity and connection descriptor for an active BEAM MCP server generation.

  Each `GenerationSupervisor` restart rotates `core_instance_id` and `token` so stale descriptors and sockets cannot authenticate against a replacement editor generation. The serialized descriptor omits `euid` while preserving the fields external MCP clients need to locate and authenticate to the socket.
  """

  alias Minga.LocalEndpoint
  alias MingaEditor.Frontend.Capabilities

  @enforce_keys [
    :core_instance_id,
    :token,
    :mode,
    :pid,
    :platform,
    :euid,
    :socket_path
  ]
  defstruct version: 1,
            core_instance_id: nil,
            token: nil,
            mode: :read_only,
            workspace_root: nil,
            pid: nil,
            platform: :headless,
            euid: nil,
            socket_path: nil,
            descriptor_path: nil

  @type mode :: :read_only | :sessions

  @type t :: %__MODULE__{
          version: pos_integer(),
          core_instance_id: String.t(),
          token: String.t(),
          mode: mode(),
          workspace_root: String.t() | nil,
          pid: pos_integer(),
          platform: Capabilities.platform(),
          euid: non_neg_integer(),
          socket_path: String.t(),
          descriptor_path: String.t() | nil
        }

  @type descriptor_map :: %{
          required(:version) => pos_integer(),
          required(:core_instance_id) => String.t(),
          required(:socket) => String.t(),
          required(:token) => String.t(),
          required(:mode) => String.t(),
          required(:workspace_root) => String.t() | nil,
          required(:pid) => pos_integer(),
          required(:platform) => String.t()
        }

  @doc """
  Builds a fresh MCP identity with a newly generated `core_instance_id` and high-entropy `token`.
  """
  @spec new(keyword()) :: t()
  def new(opts) when is_list(opts) do
    core_instance_id =
      Keyword.get_lazy(opts, :core_instance_id, fn ->
        LocalEndpoint.random_secret(16)
      end)

    token =
      Keyword.get_lazy(opts, :token, fn ->
        LocalEndpoint.random_secret(32)
      end)

    %__MODULE__{
      version: Keyword.get(opts, :version, 1),
      core_instance_id: core_instance_id,
      token: token,
      mode: Keyword.fetch!(opts, :mode),
      workspace_root: Keyword.get(opts, :workspace_root),
      pid: Keyword.get_lazy(opts, :pid, fn -> System.pid() |> String.to_integer() end),
      platform: Keyword.get(opts, :platform, :headless),
      euid: Keyword.get_lazy(opts, :euid, &LocalEndpoint.current_euid/0),
      socket_path: Keyword.fetch!(opts, :socket_path),
      descriptor_path: Keyword.get(opts, :descriptor_path)
    }
  end

  @doc """
  Converts the identity into the JSON-serializable descriptor map published on disk.

  The descriptor omits `euid` as required by the runtime directory security contract.
  """
  @spec descriptor(t()) :: descriptor_map()
  def descriptor(%__MODULE__{} = identity) do
    %{
      version: identity.version,
      core_instance_id: identity.core_instance_id,
      socket: identity.socket_path,
      token: identity.token,
      mode: Atom.to_string(identity.mode),
      workspace_root: identity.workspace_root,
      pid: identity.pid,
      platform: Atom.to_string(identity.platform)
    }
  end
end
