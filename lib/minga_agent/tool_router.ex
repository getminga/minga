# credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry

defmodule MingaAgent.ToolRouter do
  @moduledoc """
  Routes file tools through the live project view, or directly to an open buffer or disk.

  Mutations require an editable owner. That owner checks the full-source revision
  and commits the complete mutation in its serialized callback.
  """

  alias Minga.Buffer
  alias MingaAgent.ProjectView
  alias MingaAgent.ToolRouter.Context
  alias MingaAgent.ToolRouter.SearchContext
  alias MingaAgent.ToolRouter.SourceCapture

  @typedoc "Routing context passed by tool callbacks."
  @type context :: Context.t()

  @typedoc "Trusted execution and filtering context for search tools."
  @type search_context :: SearchContext.t()

  @typep route_result(value) :: {:ok, value} | {:error, term()}

  @doc "Builds a routing context, optionally bound to the live project view."
  @spec context(ProjectView.t() | nil) :: context()
  def context(project_view \\ nil), do: %Context{project_view: project_view}

  @doc "Reads from the live project view or an open buffer, then disk if no view is configured."
  @spec read_file(context(), String.t()) :: {:ok, binary()} | {:error, term()}
  def read_file(%Context{project_view: %ProjectView{} = view}, path) do
    with {:ok, logical_path} <- ProjectView.logical_path(view, path) do
      ProjectView.read_file(view, logical_path)
    end
  end

  def read_file(%Context{}, path) do
    case Buffer.pid_for_file(path) do
      {:ok, pid} -> {:ok, Buffer.content(pid)}
      :not_found -> File.read(path)
    end
  catch
    :exit, reason -> {:error, {:buffer_unavailable, reason}}
  end

  @doc "Captures a routed source with exact retained bytes and an atomic revision."
  @spec capture_file(
          context(),
          String.t(),
          GenServer.server() | nil,
          MingaAgent.Tool.Context.capture_key() | nil,
          keyword()
        ) ::
          {:ok, MingaAgent.Tool.Output.t()}
          | {:error, MingaAgent.Tool.Output.t() | term()}
  def capture_file(%Context{} = context, path, artifact_store, capture_key, opts \\ []) do
    SourceCapture.capture(context, path, artifact_store, capture_key, opts)
  end

  @doc "Checks the same writable route used for execution and pins it for approval."
  @spec preflight_mutation(
          context(),
          String.t(),
          String.t(),
          Minga.Buffer.FileMutation.expectation(),
          Minga.Buffer.FileMutation.operation()
        ) :: ProjectView.mutation_preview()
  def preflight_mutation(
        %Context{project_view: %ProjectView{} = view},
        _root,
        path,
        expected,
        operation
      ),
      do: ProjectView.preflight_mutation(view, path, expected, operation, :project_view)

  def preflight_mutation(%Context{}, root, path, expected, operation) do
    with {:ok, view} <- ProjectView.direct(root) do
      ProjectView.preflight_mutation(view, path, expected, operation, :buffer)
    end
  end

  @doc """
  Commits one complete conditional file mutation at the selected content owner.

  An open buffer with your unsaved edits holds the mutation until you save it (ADR-0012, decision 4). A direct view edits the project live through buffers, starting a buffer with no window for a file you do not have open, and leases each buffer it edits (decision 8).

  Options (`MingaAgent.ProjectView.mutate_opt/0`): `on_wait`, called with the buffer's pid when it starts waiting, and `lease_holder`, the process whose life a buffer lease lasts, normally the task's turn. It defaults to the calling process.
  """
  @spec conditional_mutate(
          context(),
          String.t(),
          Minga.Buffer.FileMutation.expectation(),
          Minga.Buffer.FileMutation.operation(),
          [ProjectView.mutate_opt()]
        ) :: {:ok, Minga.Buffer.FileMutation.Receipt.t()} | {:error, term()}
  def conditional_mutate(context, path, expected, operation, opts \\ [])

  def conditional_mutate(
        %Context{project_view: %ProjectView{} = view},
        path,
        expected,
        operation,
        opts
      ) do
    with {:ok, logical_path} <- ProjectView.logical_path(view, path) do
      ProjectView.conditional_mutate(view, logical_path, expected, operation, opts)
    end
  end

  def conditional_mutate(%Context{} = context, path, expected, operation, opts) do
    identity = {:buffer, path}

    with {:ok, target} <-
           ProjectView.approved_file_target(Keyword.get(opts, :approved_target), identity),
         {:ok, buffer} <- Buffer.pid_for_file(path),
         :ok <- Buffer.lease(buffer, Keyword.get(opts, :lease_holder, self())) do
      buffer_opts = [{:target, target} | Keyword.take(opts, [:on_wait, :admission])]

      Buffer.conditional_mutate(
        buffer,
        expected,
        operation,
        identity,
        context.edit_source,
        buffer_opts
      )
    else
      :not_found -> {:error, :editable_view_unavailable}
      {:error, _reason} = error -> error
    end
  catch
    :exit, reason -> {:error, {:buffer_unavailable, reason}}
  end

  @doc """
  Lists a directory through ProjectView when available.
  """
  @spec list_directory(context(), String.t()) ::
          {:ok, [ProjectView.directory_entry()]} | :passthrough | {:error, term()}
  def list_directory(%Context{project_view: %ProjectView{} = view}, path) do
    with {:ok, logical_path} <- ProjectView.logical_path(view, path) do
      ProjectView.list_directory(view, logical_path)
    end
  end

  def list_directory(%Context{}, _path), do: :passthrough

  @doc "Returns the filesystem path corresponding to `path` in the routed view."
  @spec filesystem_path(context(), String.t()) :: String.t()
  def filesystem_path(%Context{} = ctx, path) do
    case resolve_filesystem_path(ctx, path) do
      {:ok, resolved_path} -> resolved_path
      {:error, _reason} -> path
    end
  end

  @doc "Returns the working directory for shell commands."
  @spec working_dir(context()) :: String.t() | nil
  def working_dir(%Context{} = ctx) do
    case resolve_working_dir(ctx) do
      {:ok, cwd} -> cwd
      {:error, _reason} -> nil
    end
  end

  @doc "Returns environment variables for shell commands."
  @spec command_env(context()) :: [{String.t(), String.t()}]
  def command_env(%Context{} = ctx) do
    case resolve_command_env(ctx) do
      {:ok, env} -> env
      {:error, _reason} -> []
    end
  end

  @doc "Returns the filesystem path for search tools, or a tagged error if ProjectView is unavailable."
  @spec filesystem_path_result(context(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def filesystem_path_result(%Context{} = ctx, path), do: resolve_filesystem_path(ctx, path)

  @doc "Returns the trusted execution and logical filtering context for search tools."
  @spec search_context(context(), String.t()) :: {:ok, search_context()} | {:error, term()}
  def search_context(%Context{} = ctx, path) do
    with {:ok, exec_path} <- resolve_filesystem_path(ctx, path) do
      {:ok, %SearchContext{exec_path: exec_path, filter_root: path}}
    end
  end

  @doc "Returns the working directory for shell commands, or a tagged error if ProjectView is unavailable."
  @spec working_dir_result(context()) :: {:ok, String.t() | nil} | {:error, term()}
  def working_dir_result(%Context{} = ctx), do: resolve_working_dir(ctx)

  @doc "Returns environment variables for shell commands, or a tagged error if ProjectView is unavailable."
  @spec command_env_result(context()) :: {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def command_env_result(%Context{} = ctx), do: resolve_command_env(ctx)

  @spec resolve_filesystem_path(context(), String.t()) :: route_result(String.t())
  defp resolve_filesystem_path(%Context{project_view: %ProjectView{} = view} = ctx, path) do
    with {:ok, logical_path} <- ProjectView.logical_path(view, path),
         {:ok, cwd} <- resolve_working_dir(ctx) do
      {:ok, Path.expand(logical_path, cwd)}
    end
  end

  defp resolve_filesystem_path(%Context{}, path), do: {:ok, path}

  @spec resolve_working_dir(context()) :: route_result(String.t() | nil)
  defp resolve_working_dir(%Context{project_view: %ProjectView{} = view}) do
    case ProjectView.prepare_working_dir(view) do
      {:ok, cwd} -> {:ok, cwd}
      {:error, reason} -> {:error, {:project_view_unavailable, {:working_dir_failed, reason}}}
    end
  end

  defp resolve_working_dir(%Context{}), do: {:ok, nil}

  @spec resolve_command_env(context()) :: route_result([{String.t(), String.t()}])
  defp resolve_command_env(%Context{project_view: %ProjectView{} = view}) do
    case ProjectView.command_env(view) do
      env when is_list(env) -> {:ok, env}
      {:error, reason} -> {:error, {:project_view_unavailable, {:command_env_failed, reason}}}
    end
  end

  defp resolve_command_env(%Context{}), do: {:ok, []}
end
