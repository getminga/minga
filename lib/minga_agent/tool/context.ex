defmodule MingaAgent.Tool.Context do
  @moduledoc """
  Per-session runtime context for building executable agent tools.

  This is a narrow capability object. It gives tool builders the project root, routed workspace access, command working directory data, and correlation ids without exposing raw session state.

  A context bound to an admitted Session invocation also names who its edits belong to: the task is the Session's id (`session_id`) and the step is the tool call. Its routing context carries that author key (`Minga.Buffer.EditSource.minga/2`) to every buffer it edits.
  """

  alias Minga.Buffer.EditSource
  alias Minga.Git
  alias Minga.Project.ProtectedPaths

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

  @doc """
  Classifies `tool_name` and `args` for protected-file or ambiguous MCP target approval.

  Returns `{:protected, match}` when a target touches a protected path, `{:ambiguous, lines}` when `call_mcp_tool` declares a relative path whose stdio server working directory is unknown, or `:clear`.
  """
  @spec classify_call(t(), String.t(), map(), [ProtectedPaths.option()]) ::
          {:protected, ProtectedPaths.match()} | {:ambiguous, [String.t()]} | :clear
  def classify_call(%__MODULE__{} = context, tool_name, args, opts \\ [])
      when is_binary(tool_name) and is_map(args) and is_list(opts) do
    all_roots = worktree_roots(context, Keyword.get(opts, :roots, []))

    cond do
      tool_name == "call_mcp_tool" and ProtectedPaths.path_tool_call?(tool_name, args, opts) ->
        classify_mcp_call(context, args, all_roots, opts)

      ProtectedPaths.path_tool_call?(tool_name, args, opts) ->
        classify_file_paths(context, args, all_roots, opts)

      true ->
        call_opts = Keyword.merge(opts, project_root: context.project_root, roots: all_roots)

        case ProtectedPaths.for_tool_call(tool_name, args, call_opts) do
          %{} = match -> {:protected, match}
          nil -> :clear
        end
    end
  end

  @doc """
  Routes `tool_name` and `args` through any registered sibling worktree and returns the `ProtectedPaths` match for the routed checkout and resolved target, or `nil`.
  """
  @spec protected_for_call(t(), String.t(), map(), [ProtectedPaths.option()]) ::
          ProtectedPaths.match() | nil
  def protected_for_call(%__MODULE__{} = context, tool_name, args, opts \\ [])
      when is_binary(tool_name) and is_map(args) and is_list(opts) do
    case classify_call(context, tool_name, args, opts) do
      {:protected, match} -> match
      _other -> nil
    end
  end

  @doc """
  Returns the routed checkout root for `tool_name` and `args` using `for_path/2`, falling back to `context.project_root`.
  """
  @spec routed_working_directory(t(), String.t(), map()) :: String.t()
  def routed_working_directory(%__MODULE__{} = context, "call_mcp_tool", args)
      when is_map(args) do
    paths = ProtectedPaths.extract_path_args(args)

    case mcp_server_cwd(context, args) do
      {:known, cwd} ->
        route_mcp_working_directory(context, cwd, paths)

      _unknown_or_unset ->
        route_paths_working_directory(context, paths)
    end
  end

  def routed_working_directory(%__MODULE__{} = context, tool_name, args)
      when is_binary(tool_name) and is_map(args) do
    if ProtectedPaths.path_tool_call?(tool_name, args, []) do
      route_paths_working_directory(context, ProtectedPaths.extract_path_args(args))
    else
      context.project_root
    end
  end

  @spec classify_file_paths(t(), map(), [String.t()], [ProtectedPaths.option()]) ::
          {:protected, ProtectedPaths.match()} | :clear
  defp classify_file_paths(context, args, all_roots, opts) do
    case args
         |> ProtectedPaths.extract_path_args()
         |> Enum.find_value(&classify_routed_path(context, &1, all_roots, opts)) do
      %{} = match -> {:protected, match}
      nil -> :clear
    end
  end

  @spec classify_mcp_call(t(), map(), [String.t()], [ProtectedPaths.option()]) ::
          {:protected, ProtectedPaths.match()} | {:ambiguous, [String.t()]} | :clear
  defp classify_mcp_call(context, args, all_roots, opts) do
    paths = ProtectedPaths.extract_path_args(args)

    case mcp_server_cwd(context, args) do
      {:known, cwd} ->
        classify_mcp_in_cwd(context, cwd, paths, all_roots, opts)

      :ambiguous ->
        classify_ambiguous_mcp_paths(context, args, paths, all_roots, opts)

      :unset ->
        classify_file_paths(context, args, all_roots, opts)
    end
  end

  @spec classify_mcp_in_cwd(t(), String.t(), [String.t()], [String.t()], [ProtectedPaths.option()]) ::
          {:protected, ProtectedPaths.match()} | :clear
  defp classify_mcp_in_cwd(context, cwd, paths, all_roots, opts) do
    mcp_roots = Enum.uniq([cwd | all_roots])

    match =
      Enum.find_value(paths, fn path ->
        if Path.type(path) == :absolute do
          classify_routed_path(context, path, mcp_roots, opts)
        else
          call_opts = Keyword.merge(opts, project_root: cwd, roots: mcp_roots)
          ProtectedPaths.classify(path, call_opts)
        end
      end)

    case match do
      %{} = found -> {:protected, found}
      nil -> :clear
    end
  end

  @spec classify_ambiguous_mcp_paths(
          t(),
          map(),
          [String.t()],
          [String.t()],
          [ProtectedPaths.option()]
        ) :: {:protected, ProtectedPaths.match()} | {:ambiguous, [String.t()]} | :clear
  defp classify_ambiguous_mcp_paths(context, args, paths, all_roots, opts) do
    case Enum.find_value(paths, &classify_absolute_or_routed(context, &1, all_roots, opts)) do
      %{} = match ->
        {:protected, match}

      nil ->
        case Enum.find(paths, &(Path.type(&1) != :absolute)) do
          nil ->
            :clear

          rel_path ->
            {:ambiguous, [ambiguous_mcp_line(mcp_server_name(args), rel_path)]}
        end
    end
  end

  @spec classify_absolute_or_routed(t(), String.t(), [String.t()], [ProtectedPaths.option()]) ::
          ProtectedPaths.match() | nil
  defp classify_absolute_or_routed(context, path, all_roots, opts) do
    if Path.type(path) == :absolute do
      classify_routed_path(context, path, all_roots, opts)
    else
      nil
    end
  end

  @spec ambiguous_mcp_line(term(), String.t()) :: String.t()
  defp ambiguous_mcp_line(server_name, rel_path)
       when is_binary(server_name) and server_name != "" do
    "Ambiguous MCP destination: MCP server \"#{server_name}\" has no known working directory for relative path \"#{rel_path}\", so Minga cannot verify whether it targets a protected file."
  end

  defp ambiguous_mcp_line(_server_name, rel_path) do
    "Ambiguous MCP destination: MCP server working directory is unknown for relative path \"#{rel_path}\", so Minga cannot verify whether it targets a protected file."
  end

  @spec mcp_server_cwd(t(), map()) :: {:known, String.t()} | :ambiguous | :unset
  defp mcp_server_cwd(%__MODULE__{metadata: metadata}, args) do
    case Map.get(metadata, :mcp_server_cwds) do
      cwds when is_map(cwds) ->
        lookup_mcp_cwd(cwds, mcp_server_name(args))

      _no_cwds ->
        :unset
    end
  end

  @spec mcp_server_name(map()) :: term()
  defp mcp_server_name(args) do
    args
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.get("server")
  end

  @spec lookup_mcp_cwd(map(), term()) :: {:known, String.t()} | :ambiguous
  defp lookup_mcp_cwd(cwds, server) when is_binary(server) and server != "" do
    case Map.get(cwds, server) do
      cwd when is_binary(cwd) and cwd != "" -> {:known, cwd}
      _missing_or_nil -> :ambiguous
    end
  end

  defp lookup_mcp_cwd(_cwds, _server), do: :ambiguous

  @spec route_mcp_working_directory(t(), String.t(), [String.t()]) :: String.t()
  defp route_mcp_working_directory(context, cwd, paths) do
    all_roots = Enum.uniq([cwd | worktree_roots(context, [])])

    Enum.find_value(paths, fn path ->
      if Path.type(path) == :absolute do
        protected_checkout_root(context, path, all_roots)
      end
    end) || cwd
  end

  @spec route_paths_working_directory(t(), [String.t()]) :: String.t()
  defp route_paths_working_directory(context, []), do: context.project_root

  defp route_paths_working_directory(context, [first_path | _rest] = paths) do
    all_roots = worktree_roots(context, [])

    Enum.find_value(paths, fn path ->
      protected_checkout_root(context, path, all_roots)
    end) || elem(for_path(context, first_path), 0).project_root
  end

  @spec protected_checkout_root(t(), String.t(), [String.t()]) :: String.t() | nil
  defp protected_checkout_root(context, path, all_roots) do
    if classify_routed_path(context, path, all_roots, []) do
      {routed, _resolved} = for_path(context, path)
      routed.project_root
    end
  end

  @spec classify_routed_path(t(), String.t(), [String.t()], [ProtectedPaths.option()]) ::
          ProtectedPaths.match() | nil
  defp classify_routed_path(context, path, all_roots, opts) do
    {routed, resolved} = for_path(context, path)
    routed_roots = Enum.uniq([routed.project_root | all_roots])
    call_opts = Keyword.merge(opts, project_root: routed.project_root, roots: routed_roots)

    ProtectedPaths.classify(resolved, call_opts) ||
      maybe_classify_unexpanded_relative(context, routed, path, call_opts)
  end

  @spec maybe_classify_unexpanded_relative(
          t(),
          t(),
          String.t(),
          [ProtectedPaths.option()]
        ) :: ProtectedPaths.match() | nil
  defp maybe_classify_unexpanded_relative(context, routed, path, call_opts) do
    if Path.type(path) == :relative and routed.project_root == context.project_root do
      ProtectedPaths.classify(path, call_opts)
    end
  end

  @spec worktree_roots(t(), [String.t()]) :: [String.t()]
  defp worktree_roots(context, extra_roots) do
    views = Map.get(context.metadata, :worktree_views, [])
    view_roots = Enum.map(views, & &1.project_root)

    ([context.project_root | view_roots] ++ extra_roots)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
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
