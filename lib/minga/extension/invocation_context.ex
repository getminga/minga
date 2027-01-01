defmodule Minga.Extension.InvocationContext do
  @moduledoc """
  Process-local attribution for one dynamically invoked contribution callback.

  Dynamic extension callbacks enter through a framework-owned boundary. That
  boundary installs the authoritative contribution source for the duration of
  the callback so nested APIs can attribute work without inferring ownership
  from module names. The previous context is always restored, including after
  exceptions and nested invocations.

  This narrow API is intentionally suitable for the callback-invoker boundary:
  callers install a source around invocation and consumers only read it.
  """

  alias Minga.Extension.{ContributionCleanup, Publication}

  @context_key {__MODULE__, :source}
  @publication_key {__MODULE__, :publication}
  @panel_key {__MODULE__, :panel}
  @sidebar_selection_key {__MODULE__, :sidebar_selection}
  @sidebar_setup_key {__MODULE__, :sidebar_setup}
  @worker_key {__MODULE__, :worker}
  @extension_version_key {__MODULE__, :extension_version}
  @missing {__MODULE__, :missing}

  @type source :: ContributionCleanup.contribution_source()
  @type sidebar_policy :: :unrestricted | MapSet.t(String.t())
  @type publication_context ::
          Publication.origin() | {:editorless_setup, source(), [module()]} | nil

  @doc "Runs a callback with an authoritative contribution source installed."
  @spec with_source(source(), (-> result)) :: result when result: var
  def with_source(source, fun) when is_function(fun, 0) do
    previous = Process.get(@context_key, @missing)
    Process.put(@context_key, source)

    try do
      fun.()
    after
      restore(previous)
    end
  end

  @doc "Returns the authoritative source for the current dynamic invocation."
  @spec current_source() :: {:ok, source()} | :none
  def current_source do
    case Process.get(@context_key, @missing) do
      @missing -> :none
      source -> {:ok, source}
    end
  end

  @doc "Installs the lifecycle owner's publication context for a host-invoked callback."
  @spec with_publication(source(), publication_context(), (-> result)) ::
          result
        when result: var
  def with_publication(source, origin, fun) do
    previous = Process.put(@publication_key, origin)

    try do
      with_source(source, fun)
    after
      if previous,
        do: Process.put(@publication_key, previous),
        else: Process.delete(@publication_key)
    end
  end

  @doc "Returns the exact host and activation for the current invocation, if one is bound."
  @spec current_publication() :: Publication.origin() | nil
  def current_publication do
    case publication_context() do
      %{} = origin -> origin
      _ -> nil
    end
  end

  @doc "Returns the source's owned action-handler modules during intentional editorless setup."
  @spec editorless_setup_modules(source()) :: {:ok, [module()]} | :none
  def editorless_setup_modules(source) do
    with {:ok, ^source} <- current_source(),
         {:editorless_setup, ^source, modules} <- publication_context() do
      {:ok, modules}
    else
      _ -> :none
    end
  end

  @doc "Fails setup on the first rejected sidebar declaration, even if init ignores the result."
  @spec with_sidebar_setup(source(), sidebar_policy(), (-> result)) ::
          {:sidebar_setup, result, map()} | {:sidebar_setup_failed, String.t()}
        when result: var
  def with_sidebar_setup(source, policy, fun) do
    setup = %{source: source, policy: policy, failure: nil, sidebars: %{}}

    scoped(@sidebar_setup_key, setup, fn ->
      result = fun.()

      case Process.get(@sidebar_setup_key) do
        %{failure: nil, sidebars: sidebars} -> {:sidebar_setup, result, sidebars}
        %{failure: reason} -> {:sidebar_setup_failed, reason}
      end
    end)
  end

  @doc "Returns this invocation's private sidebar draft during extension startup."
  @spec sidebar_setup_entries(Publication.origin()) :: {:ok, map()} | :none
  def sidebar_setup_entries(%{source: source} = origin) do
    with {:ok, ^source} <- current_source(),
         ^origin <- current_publication(),
         %{source: ^source, sidebars: sidebars} <- Process.get(@sidebar_setup_key) do
      {:ok, sidebars}
    else
      _ -> :none
    end
  end

  @doc "Changes the private sidebar draft or uses the normal live publication path."
  @spec stage_sidebar(
          Publication.origin(),
          (map() -> {:ok, map()} | {:error, term()}),
          (-> result)
        ) ::
          :ok | {:error, term()} | result
        when result: var
  def stage_sidebar(origin, change, publish) do
    case sidebar_setup_entries(origin) do
      {:ok, sidebars} ->
        with {:ok, updated} <- change.(sidebars) do
          Process.put(@sidebar_setup_key, %{Process.get(@sidebar_setup_key) | sidebars: updated})
          :ok
        end

      :none ->
        publish.()
    end
  end

  @doc "Checks the exact sidebar ID for declarations targeting the raw-key SDK."
  @spec require_sidebar_shortcuts(source(), String.t()) :: :ok | {:error, String.t()}
  def require_sidebar_shortcuts({:extension, name} = source, id) do
    with {:ok, ^source} <- current_source(),
         false <- Process.get(@worker_key, false),
         %MapSet{} = declared <- sidebar_policy(source),
         false <- MapSet.member?(declared, id) do
      reason =
        "extension #{name} sidebar #{inspect(id)} must declare a focused keybind for this sidebar or set pointer_only?: true in Sidebar.register/2"

      case Process.get(@sidebar_setup_key) do
        %{source: ^source, failure: nil} = setup ->
          Process.put(@sidebar_setup_key, %{setup | failure: reason})

        _ ->
          :ok
      end

      {:error, reason}
    else
      _ -> :ok
    end
  end

  def require_sidebar_shortcuts(_source, _id), do: :ok

  @spec sidebar_policy(source()) :: sidebar_policy()
  defp sidebar_policy(source) do
    case Process.get(@sidebar_setup_key) do
      %{source: ^source, policy: policy} ->
        policy

      _ ->
        case current_publication() do
          %{source: ^source, sidebar_policy: policy} -> policy
          _ -> :unrestricted
        end
    end
  end

  @spec publication_context() :: publication_context()
  defp publication_context do
    unless Process.get(@worker_key), do: Process.get(@publication_key)
  end

  @type panel_scope :: {Publication.origin(), Publication.callback_binding()}
  @type registration ::
          {Minga.Command.Registry.server(), atom(), Minga.Command.Registry.registration_id()}
  @type panel_phase :: {:action, registration() | nil} | :worker | :result

  @doc "Pins panel provenance across callback invocation and submission of its returned proposal."
  @spec with_panel(panel_scope(), panel_phase(), (-> result)) :: result when result: var
  def with_panel(panel, phase, fun), do: scoped(@panel_key, {phase, panel}, fun)

  @doc "Returns the panel binding for an action or a result callback."
  @spec current_panel() :: {panel_phase(), panel_scope()} | nil
  def current_panel, do: Process.get(@panel_key)

  @doc "Pins the Editor’s selected sidebar for the duration of a synchronous callback."
  @spec with_sidebar_selection(Publication.t(), Publication.key() | nil, (-> result)) ::
          result
        when result: var
  def with_sidebar_selection(host, selected, fun),
    do: scoped(@sidebar_selection_key, {host, selected}, fun)

  @doc "Returns callback-local keyboard selection on the same publication host."
  @spec sidebar_selection(Publication.t()) :: {:ok, Publication.key() | nil} | :none
  def sidebar_selection(host) do
    case Process.get(@sidebar_selection_key) do
      {^host, selected} -> {:ok, selected}
      _other -> :none
    end
  end

  @doc "Executes background work without publication authority, including nested callbacks."
  @spec without_publication((-> result)) :: result when result: var
  def without_publication(fun), do: scoped(@worker_key, true, fun)

  @doc "Pins the calling extension's declared version for the duration of a callback."
  @spec with_extension_version(String.t() | nil, (-> result)) :: result when result: var
  def with_extension_version(version, fun) when is_function(fun, 0),
    do: scoped(@extension_version_key, version, fun)

  @doc "Returns the active extension version installed by `with_extension_version/2`, if present."
  @spec current_extension_version() :: {:ok, String.t()} | :none
  def current_extension_version do
    case Process.get(@extension_version_key) do
      version when is_binary(version) and version != "" -> {:ok, version}
      _other -> :none
    end
  end

  @spec scoped(tuple(), term(), (-> result)) :: result when result: var
  defp scoped(key, value, fun) do
    previous = Process.put(key, value)

    try do
      fun.()
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  @spec restore(source() | tuple()) :: :ok
  defp restore(@missing) do
    Process.delete(@context_key)
    :ok
  end

  defp restore(source) do
    Process.put(@context_key, source)
    :ok
  end
end
