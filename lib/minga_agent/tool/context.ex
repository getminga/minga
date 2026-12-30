defmodule MingaAgent.Tool.Context do
  @moduledoc """
  Per-session runtime context for building executable agent tools.

  This is a narrow capability object. It gives tool builders the project root, routed workspace access, command working directory data, and correlation ids without exposing raw session state.

  A context bound to an admitted Session invocation also names who its edits belong to: the task is the Session's id (`session_id`) and the step is the tool call. Its routing context carries that author key (`Minga.Buffer.EditSource.minga/2`) to every buffer it edits.
  """

  alias Minga.Buffer.EditSource
  alias Minga.Git

  alias MingaAgent.ToolRouter
  alias MingaAgent.ProjectView.PathResolver
  alias MingaAgent.Tool.Invocation
  alias MingaAgent.ToolRouter.Context, as: RouterContext
  alias MingaAgent.WorktreeScope

  @type capture_key :: {:delivery, String.t(), String.t()}
  @type image_tool_result_delivery :: MingaAgent.ModelSelection.image_tool_result_delivery()

  @typedoc "Opaque-ish runtime context passed to source-owned tool builders."
  @type t :: %__MODULE__{
          project_root: String.t(),
          git_backend: module(),
          working_folder: MingaAgent.WorkingFolder.t() | nil,
          router_context: RouterContext.t(),
          artifact_store: GenServer.server() | nil,
          capture_key: capture_key() | nil,
          image_tool_result_delivery: image_tool_result_delivery(),
          session_id: String.t() | nil,
          session_invocation: {GenServer.server(), Invocation.t()} | nil,
          approved_file_target: MingaAgent.ProjectView.approved_target() | nil,
          metadata: map()
        }

  @enforce_keys [:project_root, :router_context]
  defstruct [
    :project_root,
    :git_backend,
    :working_folder,
    :router_context,
    :artifact_store,
    :capture_key,
    :image_tool_result_delivery,
    :session_id,
    :session_invocation,
    :approved_file_target,
    metadata: %{}
  ]

  @doc "Builds a tool context from runtime values."
  @spec new(keyword()) :: t()
  def new(attrs) when is_list(attrs) do
    project_root = Keyword.fetch!(attrs, :project_root)

    router_context =
      Keyword.get_lazy(attrs, :router_context, fn ->
        ToolRouter.context(Keyword.get(attrs, :project_view))
      end)

    %__MODULE__{
      project_root: project_root,
      git_backend: Keyword.get_lazy(attrs, :git_backend, &Git.configured_backend/0),
      router_context: router_context,
      artifact_store: Keyword.get(attrs, :artifact_store),
      capture_key: Keyword.get(attrs, :capture_key),
      image_tool_result_delivery:
        Keyword.get(
          attrs,
          :image_tool_result_delivery,
          {:unsupported, :tool_result_transport}
        ),
      session_id: Keyword.get(attrs, :session_id),
      metadata: Keyword.get(attrs, :metadata, %{})
    }
  end

  @doc """
  Records where the session may work, so the executor can refuse a tool that needs a folder the session does not have.

  A context without this decision (`nil`) is not restricted: its builder supplied an explicit project root.
  """
  @spec put_working_folder(t(), MingaAgent.WorkingFolder.t()) :: t()
  def put_working_folder(%__MODULE__{} = context, working_folder),
    do: %{context | working_folder: working_folder}

  @doc "Routes an absolute or relative file path in its own registered checkout."
  @spec for_path(t(), String.t()) :: {t(), String.t()}
  def for_path(%__MODULE__{} = context, path) do
    absolute = Path.expand(path, context.project_root)
    views = Map.get(context.metadata, :worktree_views, [])
    current = context.router_context.project_view

    {view, absolute} = worktree_path(views, context.project_root, path, absolute)

    case view do
      %{project_root: root} = view
      when root != context.project_root ->
        if current && MingaAgent.ProjectView.active?(current) &&
             (not WorktreeScope.inside?(absolute, context.project_root) ||
                byte_size(root) > byte_size(context.project_root)) do
          router_context = RouterContext.with_view(context.router_context, view)
          {%{context | project_root: root, router_context: router_context}, absolute}
        else
          {context, absolute}
        end

      _ ->
        {context, absolute}
    end
  end

  # A relative sibling path may be written from a root reached through an
  # alias (such as /var on macOS). Resolve only the trusted root, not the
  # requested file or any symlinks inside the checkout.
  @spec worktree_path(WorktreeScope.t(), String.t(), String.t(), String.t()) ::
          {MingaAgent.ProjectView.t() | nil, String.t()}
  defp worktree_path(views, root, path, absolute) do
    view = WorktreeScope.containing(views, absolute)

    if is_nil(view) and views != [] and Path.type(path) == :relative and
         not WorktreeScope.inside?(absolute, root) do
      with {:ok, canonical} <- Minga.Project.Root.canonical_path(root),
           canonical_path = Path.expand(path, canonical),
           %MingaAgent.ProjectView{} = alternate <-
             WorktreeScope.containing(views, canonical_path) do
        {alternate, canonical_path}
      else
        _unavailable -> {nil, absolute}
      end
    else
      {view, absolute}
    end
  end

  @doc "Scopes a record-owned artifact capability to one durably admitted tool call."
  @spec for_tool_call(t(), GenServer.server(), String.t(), String.t()) :: t()
  def for_tool_call(%__MODULE__{} = context, artifact_store, checkpoint_id, tool_call_id)
      when (is_pid(artifact_store) or is_atom(artifact_store) or is_tuple(artifact_store)) and
             is_binary(checkpoint_id) and is_binary(tool_call_id) do
    %{
      context
      | artifact_store: artifact_store,
        capture_key: {:delivery, checkpoint_id, tool_call_id}
    }
  end

  @doc """
  Binds the admitted invocation to the Session that authorized it, in the task `task_id`.

  The invocation's edits are attributed to Minga in that task, with the tool call as their step.
  """
  @spec bind_session_invocation(t(), GenServer.server(), Invocation.t(), String.t()) :: t()
  def bind_session_invocation(
        %__MODULE__{} = context,
        session,
        %Invocation{} = invocation,
        task_id
      )
      when is_binary(task_id) do
    source = EditSource.minga(task_id, invocation.call_id)

    %{
      context
      | session_invocation: {session, invocation},
        session_id: task_id,
        router_context: RouterContext.attribute(context.router_context, source)
    }
  end

  @doc "Restricts this invocation's file write to the offered diff's checkout and destination."
  @spec bind_file_approval(t(), MingaAgent.ProjectView.approved_target()) :: t()
  def bind_file_approval(%__MODULE__{} = context, approved_target),
    do: %{context | approved_file_target: approved_target}

  @doc "Makes a file write wait visibly on the named file and leases its buffer for the turn."
  @spec file_mutation_options(t(), String.t()) :: [MingaAgent.ProjectView.mutate_opt()]
  def file_mutation_options(%__MODULE__{} = context, path) do
    %{metadata: metadata, session_invocation: invocation} = context

    on_wait =
      case Map.get(metadata, :save_wait_callback) do
        callback when is_function(callback, 2) ->
          [on_wait: fn buffer -> callback.(path, buffer) end]

        nil ->
          []
      end

    opts = [{:lease_holder, Map.get(metadata, :lease_holder, self())} | on_wait]

    opts =
      if context.approved_file_target,
        do: [{:approved_target, context.approved_file_target} | opts],
        else: opts

    case invocation do
      {session, invocation} ->
        [
          {:admission,
           &MingaAgent.Session.register_live_effect(session, invocation, &1, {:file, path})}
          | opts
        ]

      nil ->
        opts
    end
  end

  @doc "Returns opts accepted by `MingaAgent.Tools.all/1`."
  @spec tools_opts(t()) :: keyword()
  def tools_opts(%__MODULE__{} = context) do
    [
      project_root: context.project_root,
      project_view: context.router_context.project_view,
      parent_session: Map.get(context.metadata, :parent_session),
      shell_output_callback: Map.get(context.metadata, :shell_output_callback),
      artifact_store: context.artifact_store,
      capture_key: context.capture_key,
      image_tool_result_delivery: context.image_tool_result_delivery
    ]
  end

  @doc "Reads a file through the session router."
  @spec read_file(t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def read_file(%__MODULE__{} = context, path) do
    ToolRouter.read_file(context.router_context, path)
  end

  @doc "Captures a routed file with exact retained bytes and source revision."
  @spec capture_file(t(), String.t(), keyword()) ::
          {:ok, MingaAgent.Tool.Output.t()}
          | {:error, MingaAgent.Tool.Output.t() | term()}
  def capture_file(%__MODULE__{} = context, path, opts \\ []) when is_binary(path) do
    capture_opts =
      Keyword.put(opts, :image_tool_result_delivery, context.image_tool_result_delivery)

    ToolRouter.capture_file(
      context.router_context,
      path,
      context.artifact_store,
      context.capture_key,
      capture_opts
    )
  end

  @doc "Fetches exact retained bytes from this record's artifact owner without replaying a tool."
  @spec fetch_output(t(), MingaAgent.Tool.Output.Reference.t(), MingaAgent.Tool.Output.Range.t()) ::
          {:ok, term()} | {:error, term()}
  def fetch_output(%__MODULE__{artifact_store: nil}, _reference, _range),
    do: {:error, :retention_unavailable}

  def fetch_output(%__MODULE__{} = context, reference, range) do
    MingaAgent.ArtifactStore.fetch(context.artifact_store, reference, range)
  end

  @doc "Commits one revision-checked file mutation through the session's content owner."
  @spec conditional_mutate(
          t(),
          String.t(),
          Minga.Buffer.FileMutation.expectation(),
          Minga.Buffer.FileMutation.operation()
        ) :: {:ok, Minga.Buffer.FileMutation.Receipt.t()} | {:error, term()}
  def conditional_mutate(%__MODULE__{} = context, path, expected, operation) do
    with {:ok, shown} <- PathResolver.logical_path(context.project_root, path) do
      ToolRouter.conditional_mutate(
        context.router_context,
        path,
        expected,
        operation,
        file_mutation_options(context, shown)
      )
    end
  end

  @doc "Returns the command working directory for this context."
  @spec working_dir(t()) :: String.t() | nil
  def working_dir(%__MODULE__{} = context), do: ToolRouter.working_dir(context.router_context)

  @doc "Returns command environment entries for this context."
  @spec command_env(t()) :: [{String.t(), String.t()}]
  def command_env(%__MODULE__{} = context), do: ToolRouter.command_env(context.router_context)
end
