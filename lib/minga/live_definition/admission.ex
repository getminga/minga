defmodule Minga.LiveDefinition.Admission do
  @moduledoc "Serializes local trial grants, exact code replacement, and admission of checks and findings."

  use GenServer

  alias Minga.Buffer
  alias Minga.Buffer.TextSnapshot
  alias Minga.Config.{CommandFindings, CommandInput}
  alias Minga.LiveDefinition.{Artifact, SaveCoordinator, Source}

  @max_units 32
  @callback_deadline 500
  @drain_deadline 750
  @receipt_deadline 5_000
  @max_callbacks 4
  @callback_heap_words 4_000_000

  @type scope :: %{
          optional(:attachment) => {String.t(), MingaAgent.CommandHelp.t() | nil},
          editor: pid(),
          workspace: String.t(),
          session: pid(),
          origin: String.t()
        }
  @type offer :: %{
          unit: String.t(),
          epoch: reference(),
          name: String.t(),
          description: String.t(),
          origin: String.t(),
          revision: binary()
        }
  @type help_detail :: %{
          unit: String.t(),
          grant: reference(),
          epoch: reference() | nil,
          name: String.t(),
          description: String.t(),
          origin: String.t(),
          revision: binary() | nil
        }
  @type server :: GenServer.server()
  @typep failure :: {:error, term()}
  @typep view_witness ::
           {pid(), String.t() | nil,
            [{String.t(), reference(), reference() | nil, binary() | nil}]}

  @doc "Starts the owner. Accepted artifacts and in-flight worker identities survive owner restart within the VM."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Records an inspected proposal without creating an execution grant."
  @spec inspect_source(scope(), String.t(), server()) :: {:ok, map()} | {:error, term()}
  def inspect_source(scope, path, server \\ __MODULE__) do
    with {:ok, proposal} <- read_proposal(path) do
      record_inspection(scope, proposal, server)
    end
  end

  @doc "Reads and classifies the proposal off the editor event loop."
  @spec read_proposal(String.t()) ::
          {:ok, {Source.frozen(), :ok | {:error, String.t()}}} | {:error, term()}
  def read_proposal(path) do
    with {:ok, declaration} <- Source.read(path),
         {:ok, frozen} <- Source.freeze(declaration) do
      {:ok, {frozen, Source.eligible(frozen)}}
    end
  end

  @doc "Attaches inert inspection evidence to the originating editor."
  @spec record_inspection(scope(), {Source.frozen(), :ok | failure()}, server()) ::
          {:ok, map()} | failure()
  def record_inspection(scope, {frozen, eligibility}, server \\ __MODULE__),
    do: call(server, {:inspect, scope, frozen, eligibility})

  @doc "Consumes the exact local approval, rechecking the saved proposal before compilation."
  @spec authorize(reference(), server()) :: :ok | failure()
  def authorize(inspection, server \\ __MODULE__), do: call(server, {:authorize, inspection})

  @doc "Discards an inspection without preparing anything."
  @spec decline(reference(), server()) :: :ok | failure()
  def decline(inspection, server \\ __MODULE__), do: call(server, {:decline, inspection})

  @doc "Records a completed write from the originating editor."
  @spec saved(String.t(), binary(), server()) :: :ok | :ignored | failure()
  def saved(path, digest, server \\ __MODULE__), do: call(server, {:saved, path, digest})

  @doc "Begins an explicit group on a trial owned by this editor."
  @spec begin_group(String.t(), [String.t()], server()) :: {:ok, reference()} | failure()
  def begin_group(unit, changed, server \\ __MODULE__),
    do: call(server, {:begin_group, unit, changed})

  @doc "Records a completed member of an explicit save group."
  @spec group_member(String.t(), reference(), String.t(), binary(), server()) :: :ok | failure()
  def group_member(unit, group, path, digest, server \\ __MODULE__),
    do: call(server, {:group_member, unit, group, path, digest})

  @doc "Consumes the group's one explicit completion."
  @spec complete_group(String.t(), reference(), server()) :: :ok | failure()
  def complete_group(unit, group, server \\ __MODULE__),
    do: call(server, {:complete_group, unit, group})

  @doc "Aborts the group without starting preparation."
  @spec abort_group(String.t(), reference(), server()) :: :ok | failure()
  def abort_group(unit, group, server \\ __MODULE__),
    do: call(server, {:abort_group, unit, group})

  @doc "Withdraws authority for this editor's trial."
  @spec revoke(String.t(), server()) :: :ok | failure()
  def revoke(unit, server \\ __MODULE__), do: call(server, {:revoke, unit})

  @doc "Revokes a conversation's trials before its editor changes its project or attachment."
  @spec conversation_changed(pid(), server()) :: :ok | failure()
  def conversation_changed(session, server \\ __MODULE__),
    do: call(server, {:conversation_changed, session})

  @doc "Reinstalls the previous accepted revision using the current local grant."
  @spec restore(String.t(), server()) :: :ok | failure()
  def restore(unit, server \\ __MODULE__), do: call(server, {:restore, unit})

  @doc "Lists active offers for the originating editor and workspace."
  @spec offers(String.t() | nil, server()) :: [offer()]
  def offers(workspace, server \\ __MODULE__) do
    case call(server, {:offers, workspace}) do
      {:ok, offers} -> offers
      {:error, _reason} -> []
    end
  end

  @doc "Lists the originating editor's trials and their live save groups."
  @spec trials(String.t() | nil, server()) :: [map()]
  def trials(workspace, server \\ __MODULE__) do
    case call(server, {:trials, workspace}) do
      {:ok, trials} -> trials
      {:error, _reason} -> []
    end
  end

  @doc "Reads scoped trial facts with a witness the built-in conversation can recheck without reading them again."
  @spec view(String.t() | nil, server()) :: {:ok, [help_detail()], view_witness()} | failure()
  def view(workspace, server \\ __MODULE__), do: call(server, {:offer_view, workspace})

  @doc "Checks a scoped read witness without returning any editor or source information."
  @spec current_view?(view_witness(), server()) :: boolean()
  def current_view?(witness, server \\ __MODULE__),
    do: call(server, {:offer_view_current, witness}) == true

  @doc "Issues one callback reservation bound to an actual editor invocation."
  @spec reserve(offer(), String.t() | nil, reference(), server()) ::
          {:ok, reference()} | failure()
  def reserve(offer, workspace, invocation, server \\ __MODULE__),
    do: call(server, {:reserve, offer, workspace, invocation})

  @doc "Consumes a callback reservation from the editor's host worker."
  @spec run(reference(), String.t(), server()) :: {:ok, String.t(), [map()]} | failure()
  def run(ticket, text, server \\ __MODULE__), do: call(server, {:run, ticket, text}, :infinity)

  @doc "Consumes a one-use result receipt and records the Quickfix list if the input is current."
  @spec commit_findings(reference(), reference(), non_neg_integer(), server()) :: :ok | failure()
  def commit_findings(ticket, invocation, list, server) do
    commit_findings(ticket, invocation, list, nil, server)
  end

  @spec commit_findings(
          reference(),
          reference(),
          non_neg_integer(),
          {pid(), TextSnapshot.identity()} | nil,
          server()
        ) :: :ok | failure()
  def commit_findings(ticket, invocation, list, input, server) do
    # The buffer lookup has its own timeout. Wait for the owner to settle list ownership before returning.
    call(server, {:commit_findings, ticket, invocation, list, input}, :infinity)
  end

  @doc "Checks exact ownership immediately before a native Quickfix visit."
  @spec current_list?(non_neg_integer(), String.t() | nil, server()) :: boolean()
  def current_list?(list, workspace, server \\ __MODULE__),
    do: call(server, {:current_list, list, workspace}) == true

  defp call(server, message, timeout \\ 5_000) do
    GenServer.call(server, message, timeout)
  catch
    :exit, _reason -> {:error, :admission_unavailable}
  end

  @impl GenServer
  def init(opts) do
    {load, store} = Keyword.get_lazy(opts, :journal, &production_journal/0)

    state = %{
      units: load.(),
      store: store,
      inspections: %{},
      tickets: %{},
      monitors: %{},
      prepare: Keyword.get(opts, :prepare, &Artifact.prepare/1),
      install: Keyword.get(opts, :install, &Artifact.install/1),
      loaded?: Keyword.get(opts, :loaded?, &Artifact.loaded?/1),
      invoke: Keyword.get(opts, :invoke, &Artifact.invoke/2),
      drain_deadline: Keyword.get(opts, :drain_deadline, @drain_deadline)
    }

    {:ok, state, {:continue, :reconcile}}
  end

  @impl GenServer
  def handle_continue(:reconcile, state) do
    state =
      Enum.reduce(state.units, state, fn {id, previous}, state ->
        unit = %{
          previous
          | epoch: nil,
            attempt: nil,
            ready: nil,
            granted?: previous.granted? == true,
            status: :recovering,
            list: nil,
            saves: SaveCoordinator.recover(previous.saves)
        }

        retire_list(previous)
        state = put_unit(state, id, unit)
        state = monitor_scope(state, id, unit.scope)

        state =
          Enum.reduce(unit.running, state, fn {pid, _ticket}, state ->
            Process.send_after(self(), {:callback_timeout, pid, id}, @callback_deadline)
            monitor(state, pid, {:callback, id, pid})
          end)

        recover_installer(state, id, unit.installer)
      end)

    {:noreply, state}
  end

  defp recover_installer(state, id, nil), do: progress(state, id)

  defp recover_installer(state, id, %{kind: kind, pid: pid}) do
    if kind == :validation, do: Process.exit(pid, :kill)
    monitor(state, pid, {:installer, id, pid})
  end

  @impl GenServer
  def handle_call({:inspect, %{editor: editor} = scope, frozen, eligible}, {editor, _tag}, state) do
    if valid_scope?(scope) and source_in_scope?(frozen.declaration, scope.workspace) do
      ref = make_ref()
      id = frozen.declaration.path
      inspected = %{scope: scope, frozen: frozen, eligible: eligible}
      active = get_in(state.units, [id, :active])

      info = %{
        ref: ref,
        id: id,
        source: frozen,
        eligibility: eligible,
        scope: scope,
        active_revision: active && active.revision
      }

      inspections =
        Map.reject(state.inspections, fn {_ref, offer} -> offer.scope.editor == editor end)

      {:reply, {:ok, info}, %{state | inspections: Map.put(inspections, ref, inspected)}}
    else
      {:reply, {:error, :scope_unavailable}, state}
    end
  end

  def handle_call({:authorize, ref}, {editor, _tag}, state) do
    case state.inspections do
      %{^ref => %{scope: %{editor: ^editor} = scope, frozen: frozen, eligible: :ok}} ->
        state = %{state | inspections: Map.delete(state.inspections, ref)}
        authorize_inspection(state, scope, frozen)

      %{^ref => %{scope: %{editor: ^editor}, eligible: {:error, reason}}} ->
        {:reply, {:error, reason}, %{state | inspections: Map.delete(state.inspections, ref)}}

      _other ->
        {:reply, {:error, :stale_inspection}, state}
    end
  end

  def handle_call({:decline, ref}, {editor, _tag}, state) do
    case state.inspections do
      %{^ref => %{scope: %{editor: ^editor}}} ->
        {:reply, :ok, %{state | inspections: Map.delete(state.inspections, ref)}}

      _other ->
        {:reply, {:error, :stale_inspection}, state}
    end
  end

  def handle_call({:offers, workspace}, {editor, _tag}, state) do
    {:reply, {:ok, scoped_offers(state, editor, workspace)}, state}
  end

  def handle_call({:offer_view, workspace}, {editor, _tag}, state) do
    details = scoped_help(state, editor, workspace)
    {:reply, {:ok, details, view_witness(details, editor, workspace)}, state}
  end

  def handle_call({:offer_view_current, {editor, workspace, _trials} = witness}, _from, state) do
    details = scoped_help(state, editor, workspace)
    {:reply, view_witness(details, editor, workspace) == witness, state}
  end

  def handle_call({:trials, workspace}, {editor, _tag}, state) do
    trials =
      for {id, unit} <- state.units,
          grant?(unit),
          unit.scope.editor == editor and unit.scope.workspace == workspace do
        %{
          id: id,
          description: unit.declaration.description,
          files: unit.declaration.files,
          previous?: unit.previous != nil,
          grant_id: unit.grant_id,
          epoch: unit.epoch,
          previous_revision: if(unit.previous, do: unit.previous.revision),
          group: SaveCoordinator.group(unit.saves),
          status: unit.status
        }
      end

    {:reply, {:ok, Enum.sort_by(trials, & &1.id)}, state}
  end

  def handle_call({:saved, path, digest}, {editor, _tag}, state) do
    case Enum.find(state.units, fn {_id, unit} ->
           grant?(unit) and unit.scope.editor == editor and path in unit.declaration.files
         end) do
      {id, unit} -> update_save(state, id, unit, SaveCoordinator.single(unit.saves, path, digest))
      nil -> {:reply, :ignored, state}
    end
  end

  def handle_call({:begin_group, id, changed}, {editor, _tag}, state) do
    update_group(state, id, editor, &SaveCoordinator.begin_group(&1, editor, changed))
  end

  def handle_call({:group_member, id, group, path, digest}, {editor, _tag}, state) do
    update_group(state, id, editor, &SaveCoordinator.member(&1, group, editor, path, digest))
  end

  def handle_call({:abort_group, id, group}, {editor, _tag}, state) do
    update_group(state, id, editor, &SaveCoordinator.abort(&1, group, editor))
  end

  def handle_call({:complete_group, id, group}, {editor, _tag}, state) do
    case owned_unit(state, id, editor) do
      {:ok, unit} ->
        update_save(state, id, unit, SaveCoordinator.complete(unit.saves, group, editor))

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:conversation_changed, session}, {editor, _tag}, state) do
    state =
      Enum.reduce(state.units, state, fn
        {id, %{scope: %{session: ^session, editor: ^editor}}}, state -> withdraw(state, id)
        _other, state -> state
      end)

    inspections =
      Map.reject(state.inspections, fn {_ref, inspection} ->
        inspection.scope.session == session and inspection.scope.editor == editor
      end)

    {:reply, :ok, %{state | inspections: inspections}}
  end

  def handle_call({:revoke, id}, {editor, _tag}, state) do
    case state.units do
      %{^id => %{scope: %{editor: ^editor}}} -> {:reply, :ok, withdraw(state, id)}
      _other -> {:reply, {:error, :scope_unavailable}, state}
    end
  end

  def handle_call({:restore, id}, {editor, _tag}, state) do
    case owned_unit(state, id, editor) do
      {:ok, %{previous: %Artifact{} = previous} = unit} ->
        ref = make_ref()
        state = put_unit(state, id, %{unit | attempt: ref, ready: {ref, previous}})
        {:reply, :ok, close_for_install(state, id)}

      {:ok, _unit} ->
        {:reply, {:error, :no_predecessor}, state}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call(
        {:reserve, %{unit: id, epoch: epoch}, workspace, invocation},
        {editor, _tag},
        state
      )
      when is_reference(epoch) do
    case owned_unit(state, id, editor) do
      {:ok, %{epoch: ^epoch, scope: %{workspace: ^workspace}} = unit} ->
        ticket = make_ref()
        state = discard_editor_tickets(state, editor)

        record = %{
          unit: id,
          epoch: epoch,
          editor: editor,
          invocation: invocation,
          phase: :reserved
        }

        Process.send_after(self(), {:expire_ticket, ticket}, @receipt_deadline)
        state = %{state | tickets: Map.put(state.tickets, ticket, record)}

        reply =
          if map_size(unit.running) < @max_callbacks, do: {:ok, ticket}, else: {:error, :busy}

        {:reply, reply, state}

      _other ->
        {:reply, {:error, :obsolete_trial}, state}
    end
  end

  def handle_call({:run, ticket, text}, from, state) do
    with %{phase: :reserved, unit: id} = record <- Map.get(state.tickets, ticket),
         {:ok, %{running: running} = unit} when map_size(running) < @max_callbacks <-
           current_ticket(state, record) do
      dispatch_callback(state, id, unit, record, ticket, text, from)
    else
      _other -> {:reply, {:error, :obsolete_or_busy_trial}, state}
    end
  end

  def handle_call({:commit_findings, ticket, invocation, list, input}, {editor, _tag}, state) do
    {record, tickets} = Map.pop(state.tickets, ticket)
    state = %{state | tickets: tickets}

    with %{phase: :ready, editor: ^editor, invocation: ^invocation, unit: id} <- record,
         {:ok, unit} <- current_ticket(state, record),
         :ok <- current_input(input) do
      retire_list(unit)
      {:reply, :ok, put_unit(state, id, %{unit | list: list})}
    else
      _other -> {:reply, {:error, :obsolete_trial}, state}
    end
  end

  def handle_call({:current_list, list, workspace}, {editor, _tag}, state) do
    current? =
      Enum.any?(state.units, fn {_id, unit} ->
        unit.scope.editor == editor and unit.scope.workspace == workspace and unit.epoch != nil and
          unit.list == list and grant?(unit)
      end)

    {:reply, current?, state}
  end

  def handle_call({:installer_permitted, id, attempt}, {pid, _tag}, state) do
    case state.units do
      %{^id => %{installer: %{pid: ^pid, attempt: ^attempt} = installer} = unit} ->
        authorized? = installer.kind == :restore or (unit.attempt == attempt and grant?(unit))

        if authorized? do
          unit = %{unit | installer: %{installer | permitted?: true}}
          {:reply, true, put_unit(state, id, unit)}
        else
          {:reply, false, state}
        end

      _other ->
        {:reply, false, state}
    end
  end

  def handle_call({:callback_permitted, ticket}, {pid, _tag}, state) do
    permitted? =
      with %{phase: :running} = record <- Map.get(state.tickets, ticket),
           {:ok, unit} <- current_ticket(state, record) do
        Map.get(unit.running, pid) == ticket and state.loaded?.(unit.active)
      else
        _other -> false
      end

    {:reply, permitted?, state}
  end

  def handle_call({:prepare_permitted, id, attempt, initial?}, _from, state) do
    case state.units do
      %{^id => %{attempt: ^attempt, granted?: :pending} = unit} when initial? ->
        if valid_scope?(unit.scope) do
          {:reply, :ok, put_unit(state, id, %{unit | granted?: true})}
        else
          {:reply, {:error, :stale_or_revoked_proposal}, state}
        end

      %{^id => %{attempt: ^attempt} = unit} ->
        {:reply, if(grant?(unit), do: :ok, else: {:error, :stale_or_revoked_proposal}), state}

      _other ->
        {:reply, {:error, :stale_or_revoked_proposal}, state}
    end
  end

  def handle_call(_request, _from, state), do: {:reply, {:error, :invalid_request}, state}

  defp dispatch_callback(state, id, unit, record, ticket, text, from) do
    owner = self()
    invoke = state.invoke
    artifact = unit.active

    {pid, ref} =
      gated_callback(fn ->
        result =
          if call(owner, {:callback_permitted, ticket}) == true,
            do: invoke.(artifact, text),
            else: {:error, :obsolete_trial}

        send(owner, {:callback_result, ticket, self(), result})
      end)

    record = Map.merge(record, %{phase: :running, from: from})
    unit = %{unit | running: Map.put(unit.running, pid, ticket)}
    state = put_unit(state, id, unit)

    state = %{
      state
      | tickets: Map.put(state.tickets, ticket, record),
        monitors: Map.put(state.monitors, ref, {:callback, id, pid})
    }

    Process.send_after(self(), {:callback_timeout, pid, id}, @callback_deadline)
    send(pid, {:proceed, owner})
    {:noreply, state}
  end

  defp authorize_inspection(state, scope, frozen) do
    id = frozen.declaration.path

    with :ok <- check_scope(scope),
         :ok <- claim_available?(state, id, scope, frozen.declaration) do
      previous = Map.get(state.units, id)
      unit = new_unit(scope, frozen, if(previous, do: previous.known))
      next = state |> put_unit(id, unit) |> monitor_scope(id, scope)
      {:reply, :ok, start_prepare(next, id, frozen.receipts, frozen.revision)}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp check_scope(scope) do
    if valid_scope?(scope), do: :ok, else: {:error, :scope_unavailable}
  end

  defp new_unit(scope, frozen, known) do
    %{
      scope: scope,
      granted?: :pending,
      grant_id: make_ref(),
      declaration: frozen.declaration,
      saves: SaveCoordinator.new(frozen.receipts),
      active: nil,
      previous: nil,
      known: known,
      uncertain_installation?: false,
      epoch: nil,
      attempt: nil,
      ready: nil,
      installer: nil,
      running: %{},
      status: :preparing,
      list: nil
    }
  end

  defp claim_available?(state, id, scope, declaration) do
    case Map.get(state.units, id) do
      %{uncertain_installation?: true} ->
        {:error, :unresolved_installation}

      %{granted?: granted} when granted in [true, :pending] ->
        {:error, :trial_already_authorized}

      %{installer: installer, running: running} when installer != nil or map_size(running) != 0 ->
        {:error, :trial_is_draining}

      %{declaration: existing}
      when existing.files != declaration.files or existing.modules != declaration.modules ->
        {:error, :inventory_changed}

      nil when map_size(state.units) >= @max_units ->
        {:error, :too_many_trials}

      nil ->
        if overlapping?(state, scope, declaration) or loaded_collision?(declaration),
          do: {:error, :source_collision},
          else: :ok

      _prior ->
        :ok
    end
  end

  defp overlapping?(state, scope, declaration) do
    Enum.any?(state.units, fn {_id, unit} ->
      Enum.any?(unit.declaration.modules, &(&1 in declaration.modules)) or
        Enum.any?(unit.declaration.files, &(&1 in declaration.files)) or
        (unit.scope.editor == scope.editor and unit.declaration.command == declaration.command)
    end)
  end

  defp loaded_collision?(declaration) do
    Enum.any?(declaration.modules, fn name ->
      :code.where_is_file(String.to_charlist(name <> ".beam")) != :non_existing or
        Enum.any?(:code.all_loaded(), fn {module, _path} -> Atom.to_string(module) == name end)
    end)
  end

  defp update_group(state, id, editor, update) do
    case owned_unit(state, id, editor) do
      {:ok, unit} -> group_reply(state, id, unit, update.(unit.saves))
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp group_reply(state, id, unit, {:ok, group, saves}),
    do: {:reply, {:ok, group}, put_unit(state, id, %{unit | saves: saves})}

  defp group_reply(state, id, unit, {:ok, saves}),
    do: {:reply, :ok, put_unit(state, id, %{unit | saves: saves})}

  defp group_reply(state, id, unit, {:error, reason, saves}),
    do: {:reply, {:error, reason}, put_unit(state, id, %{unit | saves: saves})}

  defp group_reply(state, _id, _unit, {:error, _reason} = error),
    do: {:reply, error, state}

  defp update_save(state, id, unit, {:ok, receipts, saves}) do
    if grant?(unit) do
      next = put_unit(state, id, %{unit | saves: saves})
      {:reply, :ok, start_prepare(next, id, receipts, nil)}
    else
      {:reply, {:error, :scope_unavailable}, state}
    end
  end

  defp update_save(state, _id, _unit, {:error, _reason} = error), do: {:reply, error, state}

  defp start_prepare(state, id, receipts, expected_revision) do
    unit = Map.fetch!(state.units, id)
    attempt = make_ref()
    owner = self()
    prepare = state.prepare

    {pid, ref} =
      spawn_monitor(fn ->
        result =
          with {:ok, frozen} <- Source.freeze(unit.declaration, receipts),
               :ok <- verify_proposal(expected_revision, frozen.revision),
               :ok <- call(owner, {:prepare_permitted, id, attempt, expected_revision != nil}) do
            prepare.(frozen)
          end

        send(owner, {:prepared, id, attempt, self(), result})
      end)

    state = put_unit(state, id, %{unit | attempt: attempt, ready: nil, status: :preparing})
    %{state | monitors: Map.put(state.monitors, ref, {:prepare, id, attempt, pid})}
  end

  defp verify_proposal(nil, _revision), do: :ok
  defp verify_proposal(revision, revision), do: :ok
  defp verify_proposal(_inspected, _current), do: {:error, :stale_or_revoked_proposal}

  @impl GenServer
  def handle_info({:prepared, id, attempt, _pid, result}, state) do
    case state.units do
      %{^id => %{attempt: ^attempt} = unit} ->
        {:noreply, accept_preparation(state, id, unit, result)}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:installation_result, id, pid, result}, state) do
    case state.units do
      %{^id => %{installer: %{pid: ^pid} = installer} = unit} ->
        {:noreply, put_unit(state, id, %{unit | installer: %{installer | result: result}})}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:callback_result, ticket, _pid, result}, state) do
    case state.tickets do
      %{^ticket => %{phase: :running, from: from} = record} ->
        case current_ticket(state, record) do
          {:ok, _unit} ->
            GenServer.reply(from, result)

            {:noreply,
             %{state | tickets: Map.put(state.tickets, ticket, %{record | phase: :ready})}}

          {:error, _reason} = error ->
            GenServer.reply(from, error)
            {:noreply, %{state | tickets: Map.delete(state.tickets, ticket)}}
        end

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:expire_ticket, ticket}, state) do
    case state.tickets do
      %{^ticket => %{phase: :running, from: from}} ->
        GenServer.reply(from, {:error, :callback_timeout})

      _other ->
        :ok
    end

    {:noreply, %{state | tickets: Map.delete(state.tickets, ticket)}}
  end

  def handle_info({:callback_timeout, pid, id}, state) do
    case get_in(state.units, [id, :running, pid]) do
      nil -> :ok
      _ticket -> Process.exit(pid, :kill)
    end

    {:noreply, state}
  end

  def handle_info({:validation_timeout, id, pid}, state) do
    case state.units do
      %{^id => %{installer: %{kind: :validation, pid: ^pid}}} -> Process.exit(pid, :kill)
      _other -> :ok
    end

    {:noreply, state}
  end

  def handle_info({:drain_timeout, id, attempt}, state) do
    case state.units do
      %{^id => %{ready: {^attempt, _artifact}, installer: nil, running: running} = unit}
      when map_size(running) > 0 ->
        unit = %{unit | attempt: nil, ready: nil, status: {:rejected, :drain_timeout}}
        {:noreply, restore_or_open(put_unit(state, id, unit), id)}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    {entry, monitors} = Map.pop(state.monitors, ref)
    {:noreply, worker_finished(%{state | monitors: monitors}, entry, reason)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp worker_finished(state, {:scope, id, live_scope}, _reason) do
    case state.units do
      %{^id => %{scope: ^live_scope}} -> withdraw(state, id)
      _other -> state
    end
  end

  defp worker_finished(state, {:prepare, id, attempt, _pid}, reason) do
    case state.units do
      %{^id => %{attempt: ^attempt} = unit} when reason != :normal ->
        preparation_failed(state, id, unit, :preparation_terminated)

      _other ->
        state
    end
  end

  defp worker_finished(state, {:callback, id, pid}, _reason) do
    unit = Map.fetch!(state.units, id)
    {ticket, running} = Map.pop(unit.running, pid)
    state = put_unit(state, id, %{unit | running: running})

    state =
      case state.tickets do
        %{^ticket => %{phase: :running, from: caller}} ->
          GenServer.reply(caller, {:error, :callback_terminated})
          %{state | tickets: Map.delete(state.tickets, ticket)}

        _other ->
          state
      end

    progress(state, id)
  end

  defp worker_finished(state, {:installer, id, pid}, _reason) do
    case state.units do
      %{^id => %{installer: %{pid: ^pid} = installer}} ->
        settle_installation(state, id, installer)

      _other ->
        state
    end
  end

  defp worker_finished(state, _unknown, _reason), do: state

  defp accept_preparation(state, id, unit, {:ok, artifact}) do
    if grant?(unit) do
      next = put_unit(state, id, %{unit | ready: {unit.attempt, artifact}})
      close_for_install(next, id)
    else
      withdraw(state, id)
    end
  end

  defp accept_preparation(state, id, unit, {:error, reason}),
    do: preparation_failed(state, id, unit, reason)

  defp preparation_failed(state, id, unit, reason) do
    granted? = unit.granted? == true
    next = %{unit | granted?: granted?, attempt: nil, ready: nil, status: {:rejected, reason}}
    announce(next, "Source revision was rejected (#{format_reason(reason)})")
    state = put_unit(state, id, next)

    if next.epoch == nil and next.installer == nil and next.active != nil do
      progress(put_unit(state, id, %{next | status: :recovering}), id)
    else
      state
    end
  end

  defp close_for_install(state, id) do
    unit = Map.fetch!(state.units, id)
    {attempt, _artifact} = unit.ready
    retire_list(unit)
    unit = %{unit | epoch: nil, list: nil, status: :draining}
    Process.send_after(self(), {:drain_timeout, id, attempt}, state.drain_deadline)
    progress(put_unit(state, id, unit), id)
  end

  defp progress(state, id) do
    case state.units do
      %{^id => %{uncertain_installation?: false, installer: nil, running: running} = unit}
      when map_size(running) == 0 ->
        case {unit.status, unit.ready, grant?(unit)} do
          {:recovering, _ready, _authorized} ->
            restore_or_open(state, id)

          {_status, {attempt, artifact}, true} ->
            start_installer(state, id, unit, :candidate, attempt, artifact)

          _other ->
            state
        end

      _other ->
        state
    end
  end

  defp start_installer(state, id, unit, kind, attempt, artifact) do
    install = state.install

    start_installation_worker(state, id, unit, kind, attempt, artifact, fn ->
      with :ok <- Artifact.replaceable?(artifact, unit.known), do: install.(artifact)
    end)
  end

  defp start_validation(state, id, unit, attempt, artifact) do
    invoke = state.invoke

    start_installation_worker(state, id, unit, :validation, attempt, artifact, fn ->
      text = "\n"
      snapshot = %TextSnapshot{content: text, version: 0, sequence: 0}
      input = CommandInput.new(self(), nil, nil, snapshot)

      validate_probe(input, invoke.(artifact, text))
    end)
  end

  defp validate_probe(input, {:ok, title, rows}) do
    case CommandFindings.validate(input, CommandFindings.new(input, title, rows)) do
      {:ok, _title, _rows} -> :ok
      _invalid -> {:error, :invalid_probe_findings}
    end
  end

  defp validate_probe(_input, {:error, :unsupported_input}), do: :ok
  defp validate_probe(_input, {:error, _reason} = error), do: error

  defp start_installation_worker(state, id, unit, kind, attempt, artifact, work) do
    owner = self()

    run = fn ->
      result =
        if call(owner, {:installer_permitted, id, attempt}) == true,
          do: work.(),
          else: {:error, :superseded_or_revoked}

      send(owner, {:installation_result, id, self(), result})
    end

    {pid, ref} = if kind == :validation, do: gated_callback(run), else: gated_worker(run)

    installer = %{
      pid: pid,
      attempt: attempt,
      artifact: artifact,
      kind: kind,
      result: :pending,
      permitted?: false
    }

    ready = if kind in [:restore, :validation], do: unit.ready
    next = %{unit | installer: installer, ready: ready, status: :installing}
    state = put_unit(state, id, next)
    state = %{state | monitors: Map.put(state.monitors, ref, {:installer, id, pid})}

    if kind == :validation,
      do: Process.send_after(self(), {:validation_timeout, id, pid}, @callback_deadline)

    send(pid, {:proceed, owner})
    state
  end

  defp settle_installation(state, id, %{kind: kind, permitted?: true, result: :pending})
       when kind in [:candidate, :restore] do
    unit = Map.fetch!(state.units, id)

    state
    |> put_unit(id, %{
      unit
      | installer: nil,
        uncertain_installation?: true,
        epoch: nil,
        ready: nil,
        attempt: nil
    })
    |> unavailable(id, :unresolved_installation)
  end

  defp settle_installation(state, id, installer) do
    unit = Map.fetch!(state.units, id)

    verified? = installer.result == :ok and state.loaded?.(installer.artifact)
    eligible? = verified? and installer.attempt == unit.attempt and grant?(unit)
    unit = %{unit | installer: nil}
    unit = if verified?, do: %{unit | known: installer.artifact}, else: unit
    state = put_unit(state, id, unit)

    case {installer.kind, verified?, eligible?} do
      {:restore, true, _eligible} ->
        publish_verified(state, id)

      {:restore, false, _eligible} ->
        unavailable(state, id, :restore_failed)

      {:candidate, true, true} ->
        start_validation(state, id, unit, installer.attempt, installer.artifact)

      {:validation, true, true} ->
        unit = %{unit | active: installer.artifact, previous: unit.active, attempt: nil}
        state |> put_unit(id, unit) |> publish_verified(id)

      {_step, _verified, _eligible} ->
        if unit.attempt == installer.attempt do
          announce(unit, "Review revision was rejected (#{format_reason(installer.result)})")
        end

        restore_or_open(state, id)
    end
  end

  defp restore_or_open(state, id) do
    unit = Map.fetch!(state.units, id)

    cond do
      unit.uncertain_installation? ->
        unavailable(state, id, :unresolved_installation)

      unit.active == nil and unit.ready != nil ->
        progress(put_unit(state, id, %{unit | status: :draining}), id)

      unit.active == nil ->
        unavailable(state, id, :no_verified_revision)

      state.loaded?.(unit.active) ->
        publish_verified(state, id)

      map_size(unit.running) == 0 ->
        start_installer(state, id, unit, :restore, make_ref(), unit.active)

      true ->
        unavailable(state, id, :waiting_for_old_work)
    end
  end

  defp publish_verified(state, id) do
    unit = Map.fetch!(state.units, id)

    if grant?(unit) do
      if unit.ready do
        progress(put_unit(state, id, %{unit | status: :draining}), id)
      else
        next = %{unit | epoch: make_ref(), status: :active}
        state = put_unit(state, id, next)

        announce(
          next,
          "Active review check: #{next.declaration.description} (#{short_revision(next.active.revision)})"
        )

        state
      end
    else
      put_unit(state, id, %{unit | epoch: nil, status: :revoked})
    end
  end

  defp unavailable(state, id, reason) do
    unit = Map.fetch!(state.units, id)
    next = %{unit | epoch: nil, status: {:unavailable, reason}}
    announce(next, "Review check unavailable (#{format_reason(reason)})")
    put_unit(state, id, next)
  end

  defp withdraw(state, id) do
    unit = Map.fetch!(state.units, id)
    retire_list(unit)

    next = %{
      unit
      | granted?: false,
        epoch: nil,
        attempt: nil,
        ready: nil,
        list: nil,
        status: :revoked
    }

    put_unit(state, id, next)
  end

  defp current_input(nil), do: :ok

  defp current_input({buffer, snapshot}) do
    case Buffer.file_sync_revision(buffer) do
      ^snapshot -> :ok
      _other -> {:error, :stale_input}
    end
  catch
    :exit, _reason -> {:error, :stale_input}
  end

  defp current_ticket(state, record) do
    case owned_unit(state, record.unit, record.editor) do
      {:ok, %{epoch: epoch} = unit} when epoch == record.epoch -> {:ok, unit}
      _other -> {:error, :obsolete_trial}
    end
  end

  defp owned_unit(state, id, editor) do
    case state.units do
      %{^id => %{scope: %{editor: ^editor}} = unit} ->
        cond do
          unit.uncertain_installation? -> {:error, :unresolved_installation}
          grant?(unit) -> {:ok, unit}
          true -> {:error, :scope_unavailable}
        end

      _other ->
        {:error, :scope_unavailable}
    end
  end

  defp source_in_scope?(declaration, workspace) do
    Enum.all?([declaration.path | declaration.files], &String.starts_with?(&1, workspace <> "/"))
  end

  defp valid_scope?(%{editor: editor, session: session, workspace: workspace, origin: origin})
       when is_pid(editor) and is_pid(session) and is_binary(workspace) and is_binary(origin) do
    Process.alive?(editor) and Process.alive?(session)
  end

  defp valid_scope?(_scope), do: false

  defp grant?(unit), do: unit.granted? == true and valid_scope?(unit.scope)

  defp monitor_scope(state, id, scope) do
    state
    |> monitor(scope.editor, {:scope, id, scope})
    |> monitor(scope.session, {:scope, id, scope})
  end

  defp monitor(state, pid, purpose) do
    %{state | monitors: Map.put(state.monitors, Process.monitor(pid), purpose)}
  end

  defp gated_worker(run), do: gated(run, [:monitor])

  defp gated_callback(run),
    do:
      gated(run, [
        :monitor,
        {:max_heap_size, %{size: @callback_heap_words, kill: true, error_logger: false}}
      ])

  defp gated(run, opts) do
    owner = self()

    :erlang.spawn_opt(
      fn ->
        owner_ref = Process.monitor(owner)

        receive do
          {:proceed, ^owner} ->
            Process.demonitor(owner_ref, [:flush])
            run.()

          {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
            :ok
        end
      end,
      opts
    )
  end

  defp production_journal do
    key = {__MODULE__, :production}
    {fn -> :persistent_term.get(key, %{}) end, fn units -> :persistent_term.put(key, units) end}
  end

  defp put_unit(state, id, unit) do
    units = Map.put(state.units, id, unit)
    state.store.(units)
    %{state | units: units}
  end

  defp discard_editor_tickets(state, editor) do
    tickets =
      Map.reject(state.tickets, fn {_ticket, record} ->
        record.editor == editor and record.phase != :running
      end)

    %{state | tickets: tickets}
  end

  defp scoped_offers(state, editor, workspace) do
    for {id, unit} <- state.units,
        unit.epoch != nil,
        grant?(unit),
        unit.scope.editor == editor and unit.scope.workspace == workspace,
        do: offer(id, unit)
  end

  defp scoped_help(state, editor, workspace) do
    for {id, unit} <- state.units,
        unit.granted? in [true, :pending],
        unit.scope.editor == editor and unit.scope.workspace == workspace,
        valid_scope?(unit.scope) do
      %{
        unit: id,
        grant: unit.grant_id,
        epoch: unit.epoch,
        name: unit.declaration.command,
        description: unit.declaration.description,
        origin: unit.scope.origin,
        revision: unit.active && unit.active.revision
      }
    end
  end

  defp view_witness(details, editor, workspace) do
    trials = details |> Enum.map(&{&1.unit, &1.grant, &1.epoch, &1.revision}) |> Enum.sort()
    {editor, workspace, trials}
  end

  defp offer(id, unit) do
    %{
      unit: id,
      epoch: unit.epoch,
      name: unit.declaration.command,
      description: unit.declaration.description,
      origin: unit.scope.origin,
      revision: unit.active.revision
    }
  end

  defp announce(unit, message), do: send(unit.scope.editor, {:live_definition_notice, message})

  defp retire_list(%{list: nil}), do: :ok
  defp retire_list(unit), do: send(unit.scope.editor, {:live_definition_retired, unit.list})

  defp short_revision(revision), do: revision |> Base.encode16(case: :lower) |> binary_part(0, 12)
  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason, limit: 5, printable_limit: 120)
end
