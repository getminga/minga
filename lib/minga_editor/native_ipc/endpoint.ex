defmodule MingaEditor.NativeIPC.Endpoint do
  @moduledoc "Publishes and tears down one NativeIPC `AF_UNIX` endpoint generation via `Minga.LocalEndpoint`."

  alias Minga.LocalEndpoint
  alias MingaEditor.NativeIPC.Identity

  @max_frame 65_536
  @listen_backlog 64
  @descriptor_version 1

  @enforce_keys [:listener, :identity, :descriptor_path, :local_endpoint]
  defstruct [:listener, :identity, :descriptor_path, :local_endpoint]

  @type t :: %__MODULE__{
          listener: port(),
          identity: Identity.t(),
          descriptor_path: String.t(),
          local_endpoint: LocalEndpoint.t()
        }

  @doc "Opens a private NativeIPC endpoint and atomically publishes its descriptor."
  @spec open(keyword()) :: {:ok, t()} | {:error, term()}
  def open(opts) when is_list(opts) do
    runtime_dir = Keyword.fetch!(opts, :runtime_dir)
    base = Keyword.fetch!(opts, :identity_base)

    descriptor_fun = fn socket_path ->
      base
      |> build_identity(socket_path)
      |> Identity.descriptor(@descriptor_version)
    end

    with {:ok, %LocalEndpoint{} = local_endpoint} <-
           LocalEndpoint.open(
             runtime_dir: runtime_dir,
             euid: base.euid,
             descriptor: descriptor_fun,
             generation: {"core_instance_id", base.core_instance_id},
             max_frame: @max_frame,
             backlog: @listen_backlog
           ) do
      {:ok,
       %__MODULE__{
         listener: local_endpoint.listener,
         identity: build_identity(base, local_endpoint.socket_path),
         descriptor_path: local_endpoint.descriptor_path,
         local_endpoint: local_endpoint
       }}
    end
  end

  @doc "Idempotently closes the endpoint and removes its descriptor if still owned by this generation."
  @spec close(t()) :: :ok
  def close(%__MODULE__{local_endpoint: %LocalEndpoint{} = local_endpoint}) do
    LocalEndpoint.close(local_endpoint)
  end

  @spec build_identity(map(), String.t()) :: Identity.t()
  defp build_identity(base, socket_path) do
    Identity.new(
      app_instance_id: base.app_instance_id,
      core_instance_id: base.core_instance_id,
      app_pid: base.app_pid,
      euid: base.euid,
      launch_nonce: base.launch_nonce,
      socket_path: socket_path,
      token: base.token
    )
  end
end
