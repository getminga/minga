defmodule MingaEditor.Help.CommandFacts do
  @moduledoc "Read-only facts about commands for one editor pane and project."

  alias Minga.Buffer
  alias Minga.Command.Registry
  alias Minga.Config.Loader
  alias Minga.Help.Lookup
  alias Minga.Keymap.Active
  alias Minga.LiveDefinition.Admission
  alias MingaAgent.CommandHelp.Freshness
  alias MingaEditor.Commands
  alias MingaEditor.FocusOwner
  alias MingaEditor.KeyDispatch
  alias MingaEditor.LiveDefinitionWorkflow
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.Window

  @type origin :: %{
          editor: pid(),
          project: String.t() | nil,
          tab: Tab.id() | nil,
          window: Window.id(),
          generation: pos_integer(),
          content: Window.Content.t(),
          collapsed: {Window.id(), pos_integer(), String.t()} | nil
        }

  @type reason :: :no_subject | :unverified | :reload_in_progress | :partial_config
  @type selection :: :all | {:name, String.t()}
  @type keys :: [String.t()] | :unknown
  @type detail :: %{
          optional(:trial) => boolean(),
          optional(:trial_ready?) => boolean(),
          id: String.t(),
          name: atom() | String.t(),
          description: String.t(),
          origin: String.t(),
          registration: Registry.registration_id(),
          scope: atom() | nil,
          keys: keys(),
          eligibility: Commands.eligibility()
        }
  @type snapshot :: %{
          commands: [detail()],
          config: reference(),
          keymap: Active.routing_revision(),
          routing: {atom(), atom(), atom(), atom(), atom()},
          witness: Freshness.t()
        }

  @doc "Captures the pane in this editor, or the exact source pane of a newly opened conversation."
  @spec capture(State.t(), :active | :launching | {:window, Window.id()}) :: origin() | nil
  def capture(state, target \\ :active) do
    case origin_window(state.workspace, target) do
      %Window{} = window ->
        %{
          editor: self(),
          project: Workspace.project_root(state.workspace),
          tab: active_tab(state),
          window: window.id,
          generation: Window.accessibility_generation(window),
          content: window.content,
          collapsed: nil
        }

      nil ->
        nil
    end
  end

  @spec origin_window(Workspace.t(), :active | :launching | {:window, Window.id()}) ::
          Window.t() | nil
  defp origin_window(workspace, {:window, id}), do: Map.get(workspace.windows.map, id)

  defp origin_window(workspace, target) do
    case {target, Workspace.active_window_struct(workspace)} do
      {:launching, %{content: {:agent_chat, _}, launched_from: window}} ->
        Map.get(workspace.windows.map, window)

      {_target, window} ->
        window
    end
  end

  @doc "Keeps a known empty launcher when opening this conversation replaced its pane."
  @spec collapse_empty_launcher(State.t(), origin(), String.t()) :: origin()
  def collapse_empty_launcher(state, %{content: {:empty, :semantic}} = origin, conversation) do
    with %Workspace{} = workspace <- tab_workspace(state, origin.tab),
         false <- Map.has_key?(workspace.windows.map, origin.window),
         {id, %Window{launched_from: launcher} = window} when launcher == origin.window <-
           MingaEditor.State.Windows.find_conversation(workspace.windows, conversation) do
      %{origin | collapsed: {id, Window.accessibility_generation(window), conversation}}
    else
      _ -> origin
    end
  end

  def collapse_empty_launcher(_state, origin, _conversation), do: origin

  @doc "Checks that the original pane, buffer and project can still be inspected."
  @spec available?(State.t(), origin() | nil) :: boolean()
  def available?(state, origin), do: match?({:ok, _}, subject(state, origin))

  @doc "Reads the permitted registry rows and their current routing facts."
  @spec read(State.t(), origin() | nil, :native | :agent | :external, selection()) ::
          {:ok, snapshot()} | {:error, reason()}
  def read(state, origin, reader, selection \\ :all) do
    registry_reader = if reader == :external, do: :native, else: reader

    with {:ok, view} <- subject(state, origin),
         {:ok, generation} <- verified_generation(view.interaction.config_loader),
         {:ok, keymap} <- Active.routing_revision(view.interaction.keymap_server),
         {:ok, {filetype, filetype_identity}} <- filetype(view.workspace.buffers.active),
         {:ok, rows} <- visible_rows(view, {registry_reader, origin.project}, selection) do
      focus = routing_focus(state, origin, view)

      bindings =
        if focus in [:editor, :agent],
          do: KeyDispatch.command_bindings(view, filetype),
          else: :unavailable

      {trials, trial_view} = trials(view, origin.project, reader, selection)
      trials = prefer_explicit_trial(rows, trials, selection)
      commands = Enum.map(rows, &detail(view, &1, bindings)) ++ trials

      routing =
        {view.workspace.keymap_scope, view.interaction.editing_model, view.workspace.editing.mode,
         filetype, focus}

      witness = %Freshness{
        pane_revision: 0,
        loader: view.interaction.config_loader,
        config: generation,
        keymap: view.interaction.keymap_server,
        routing: keymap,
        registry: view.interaction.command_registry,
        subject: {registry_reader, origin.project},
        selection: selection,
        registrations: Enum.map(rows, &{&1.id, &1.registration}),
        filetype: filetype_identity,
        trial_view: trial_view
      }

      if Freshness.current?(witness, 0) do
        {:ok,
         %{
           commands: commands,
           config: generation,
           keymap: keymap,
           routing: routing,
           witness: witness
         }}
      else
        {:error, :unverified}
      end
    else
      :unavailable -> {:error, :unverified}
      {:error, _} = error -> error
    end
  rescue
    ArgumentError -> {:error, :unverified}
  catch
    :exit, _ -> {:error, :unverified}
  end

  @doc "Projects already permitted facts without registration handles or callbacks."
  @spec public_fact(detail()) :: Lookup.command_fact()
  def public_fact(command) do
    %{
      id: command.id,
      name: to_string(command.name),
      description: command.description,
      origin: command.origin,
      scope: scope_name(command),
      keys: command.keys,
      dispatch: dispatch(command)
    }
  end

  @doc "Labels the command's declared scope independently of its current eligibility."
  @spec scope_name(detail()) :: String.t()
  def scope_name(%{trial: true}), do: "this editor and workspace"
  def scope_name(%{scope: nil}), do: "any"
  def scope_name(%{scope: scope}), do: Atom.to_string(scope)

  @doc "Explains the exact invocation route for the visible editor context."
  @spec dispatch(detail()) :: String.t()
  def dispatch(%{trial: true, eligibility: :eligible} = entry),
    do: "Open Execute command and select #{entry.description} under Review checks"

  def dispatch(%{trial: true, trial_ready?: false}), do: "This trial has no callable revision"

  def dispatch(%{trial: true, eligibility: {:unavailable, _reason}}),
    do: "Open a local file buffer in this workspace to run this check"

  def dispatch(%{eligibility: eligibility}), do: explain_eligibility(eligibility)

  @spec trials(State.t(), String.t() | nil, atom(), selection()) :: {[detail()], term()}
  defp trials(_view, _project, :external, _selection), do: {[], nil}

  defp trials(view, project, _reader, selection) do
    case Admission.view(project) do
      {:ok, offers, witness} ->
        rows =
          offers
          |> Enum.filter(&trial_selected?(&1, selection))
          |> Enum.map(&trial_detail(view, project, &1))

        {rows, witness}

      {:error, _reason} ->
        {[], nil}
    end
  end

  defp prefer_explicit_trial([], trials, _selection), do: trials
  defp prefer_explicit_trial(_rows, trials, :all), do: trials
  defp prefer_explicit_trial(_rows, trials, {:name, "review-check/" <> _name}), do: trials
  defp prefer_explicit_trial(_rows, _trials, {:name, _name}), do: []

  defp trial_selected?(_offer, :all), do: true

  defp trial_selected?(offer, {:name, name}),
    do: name in [offer.name, "review-check/" <> offer.name]

  defp trial_detail(view, project, offer) do
    origin =
      cond do
        offer.epoch ->
          "#{offer.origin}, active revision #{short_revision(offer.revision)}"

        offer.revision ->
          "#{offer.origin}, last verified revision #{short_revision(offer.revision)}"

        true ->
          offer.origin
      end

    %{
      id: "command:review-check/" <> offer.name,
      name: offer.name,
      description: offer.description,
      origin: origin,
      registration: offer.epoch || offer.grant,
      scope: nil,
      keys: [],
      eligibility: trial_eligibility(offer, view.workspace.buffers.active, project),
      trial: true,
      trial_ready?: offer.epoch != nil
    }
  end

  defp short_revision(revision), do: revision |> Base.encode16(case: :lower) |> binary_part(0, 12)

  defp trial_eligibility(%{epoch: nil}, _buffer, _project), do: {:unavailable, :wrong_scope}

  defp trial_eligibility(_offer, buffer, project) when is_pid(buffer) do
    case LiveDefinitionWorkflow.input_scope(buffer, Buffer.file_path(buffer), project) do
      :ok -> :eligible
      {:error, :outside_trial_workspace} -> {:unavailable, :wrong_scope}
      {:error, :no_buffer} -> {:unavailable, :no_buffer}
    end
  end

  defp trial_eligibility(_offer, _buffer, _project), do: {:unavailable, :no_buffer}

  @doc "Explains why live command facts could not be shown."
  @spec explain(reason()) :: String.t()
  def explain(:no_subject), do: "No authorized editor pane is available to inspect."
  def explain(:unverified), do: "Current command facts could not be verified."

  def explain(:reload_in_progress),
    do: "Current command facts could not be verified while configuration is reloading."

  def explain(:partial_config),
    do: "Current command facts could not be verified after a configuration load failed."

  @doc "Explains the registry dispatch checks in the inspected context."
  @spec explain_eligibility(Commands.eligibility()) :: String.t()
  def explain_eligibility(:eligible),
    do: "Eligible in this context (scope and buffer checks passed)"

  def explain_eligibility({:unavailable, :wrong_scope}),
    do: "Unavailable here (requires a different scope)"

  def explain_eligibility({:unavailable, :no_buffer}),
    do: "Unavailable here (requires an active buffer)"

  @spec subject(State.t(), origin() | nil) :: {:ok, State.t()} | {:error, :no_subject}
  defp subject(state, %{editor: editor} = origin) when editor == self() do
    with %Workspace{} = workspace <- tab_workspace(state, origin.tab),
         :ok <- project_matches(workspace, origin.project),
         %Workspace{} = view <- pane_workspace(workspace, origin),
         :ok <- verify_buffer(view, origin.content) do
      {:ok, %{state | workspace: view}}
    else
      _ -> {:error, :no_subject}
    end
  end

  defp subject(_state, _origin), do: {:error, :no_subject}

  @spec project_matches(Workspace.t(), String.t() | nil) :: :ok | :error
  defp project_matches(workspace, project),
    do: if(Workspace.project_root(workspace) == project, do: :ok, else: :error)

  @spec pane_workspace(Workspace.t(), origin()) :: Workspace.t() | nil
  defp pane_workspace(workspace, %{collapsed: {id, generation, conversation}, window: source}) do
    with false <- Map.has_key?(workspace.windows.map, source),
         %Window{
           content: {:agent_chat, ^conversation},
           launched_from: ^source,
           accessibility_generation: ^generation
         } <- Map.get(workspace.windows.map, id) do
      workspace
      |> Workspace.set_buffers(
        MingaEditor.State.Buffers.set_active_override(workspace.buffers, nil)
      )
      |> Workspace.set_keymap_scope(:editor)
      |> Workspace.leave_conversation_mode()
    else
      _ -> nil
    end
  end

  defp pane_workspace(workspace, origin) do
    case Map.get(workspace.windows.map, origin.window) do
      %Window{} = window ->
        if same_window?(window, origin), do: Workspace.inspect_window(workspace, origin.window)

      nil ->
        nil
    end
  end

  @spec same_window?(Window.t(), origin()) :: boolean()
  defp same_window?(window, origin) do
    Window.accessibility_generation(window) == origin.generation and
      window.content == origin.content and
      case window.content do
        {:buffer, pid} -> Process.alive?(pid)
        _ -> true
      end
  end

  @spec active_tab(State.t()) :: Tab.id() | nil
  defp active_tab(state) do
    case Runtime.active_tab(state.shell_runtime) do
      %Tab{id: id} -> id
      nil -> nil
    end
  end

  @spec tab_workspace(State.t(), Tab.id() | nil) :: Workspace.t() | nil
  defp tab_workspace(state, tab) do
    if active_tab(state) == tab do
      state.workspace
    else
      with %TabBar{} = tab_bar <- Runtime.traditional_tab_bar(state.shell_runtime),
           %Tab{context: context} when is_map(context) <- TabBar.get(tab_bar, tab),
           %{windows: _, buffers: _, file_tree: _, editing: _, keymap_scope: _} <-
             TabContext.to_workspace_map(context) do
        Workspace.restore_tab_context(state.workspace, context)
      else
        _ -> nil
      end
    end
  end

  @spec routing_focus(State.t(), origin(), State.t()) :: atom()
  defp routing_focus(state, origin, view) do
    if active_tab(state) == origin.tab and state.workspace.windows.active == origin.window do
      FocusOwner.derive(view).surface
    else
      view.workspace.keymap_scope
    end
  end

  @spec verify_buffer(Workspace.t(), Window.Content.t()) :: :ok | :error
  defp verify_buffer(%{buffers: %{active: pid}}, {:buffer, pid}), do: :ok
  defp verify_buffer(%{buffers: %{active: nil}}, {kind, _}) when kind != :buffer, do: :ok
  defp verify_buffer(_workspace, _content), do: :error

  @spec verified_generation(GenServer.server()) :: {:ok, reference()} | {:error, reason()}
  defp verified_generation(server) do
    case Loader.command_generation(server) do
      {generation, :verified} -> {:ok, generation}
      {_generation, :reloading} -> {:error, :reload_in_progress}
      {_generation, :partial} -> {:error, :partial_config}
      :unavailable -> {:error, :unverified}
    end
  end

  @doc "The pane context relevant to Help, without reading the command or keymap owners."
  @spec pane_stamp(State.t(), origin()) :: tuple() | :unavailable
  def pane_stamp(state, origin) do
    case subject(state, origin) do
      {:ok, view} ->
        focus = routing_focus(state, origin, view)

        {view.workspace.keymap_scope, view.interaction.editing_model, view.workspace.editing.mode,
         focus, Minga.Editing.owns_next_key?(view), view.workspace.agent_ui.panel.input_focused,
         view.frontend.capabilities}

      _ ->
        :unavailable
    end
  end

  @spec filetype(pid() | nil) ::
          {:ok, {atom(), {pid(), {atom(), reference()}} | nil}} | {:error, :unverified}
  defp filetype(nil), do: {:ok, {:text, nil}}

  defp filetype(pid) do
    case Buffer.filetype_identity(pid) do
      {filetype, _revision} = version -> {:ok, {filetype, {pid, version}}}
      nil -> {:error, :unverified}
    end
  end

  @spec visible_rows(State.t(), Registry.subject(), selection()) ::
          {:ok, [Registry.detail()]} | {:error, :unverified}
  defp visible_rows(state, subject, selection) do
    server = state.interaction.command_registry

    if Registry.available?(server) do
      {:ok, rows(server, subject, selection)}
    else
      {:error, :unverified}
    end
  end

  @spec rows(Registry.server(), Registry.subject(), selection()) :: [Registry.detail()]
  defp rows(server, subject, :all), do: Enum.sort_by(Registry.details(server, subject), & &1.id)

  defp rows(server, subject, {:name, name}) do
    case Registry.detail(server, subject, name) do
      {:ok, row} -> [row]
      :error -> []
    end
  end

  @spec detail(State.t(), Registry.detail(), {:ok, %{atom() => [String.t()]}} | :unavailable) ::
          detail()
  defp detail(view, row, bindings) do
    keymap_scope = view.workspace.keymap_scope
    buffer? = is_pid(view.workspace.buffers.active)

    keys =
      case bindings do
        {:ok, routes} -> Map.get(routes, row.name, [])
        :unavailable -> :unknown
      end

    row
    |> Map.delete(:requires_buffer)
    |> Map.merge(%{
      keys: keys,
      eligibility: Commands.eligibility(row.scope, row.requires_buffer, keymap_scope, buffer?)
    })
  end
end
