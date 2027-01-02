defmodule Minga.LiveDefinition.AdmissionTest do
  use ExUnit.Case, async: true

  alias Minga.LiveDefinition.{Admission, Artifact, Source}

  @module "Elixir.Minga.LiveDefinition.Units.AdmissionFixture"
  @source "check.ex"

  @tag :tmp_dir
  test "decline and a changed initial proposal never launch preparation", %{tmp_dir: dir} do
    parent = self()

    {owner, _loaded} =
      owner(
        prepare: fn frozen ->
          send(parent, :preparing)
          prepare(frozen)
        end
      )

    {scope, path} = project(dir)

    assert {:ok, %{ref: declined, eligibility: :ok}} =
             Admission.inspect_source(scope, path, owner)

    assert :ok = Admission.decline(declined, owner)
    assert {:error, :stale_inspection} = Admission.authorize(declined, owner)

    assert {:ok, %{ref: stale}} = Admission.inspect_source(scope, path, owner)
    write_source(scope.workspace, "TRUNCATE")
    assert :ok = Admission.authorize(stale, owner)
    assert_receive {:live_definition_notice, "Source revision was rejected" <> _}
    refute_receive :preparing
    assert Admission.offers(scope.workspace, owner) == []
  end

  @tag :tmp_dir
  test "revocation fences a preparation that was already admitted", %{tmp_dir: dir} do
    parent = self()

    {owner, loaded} =
      owner(
        prepare: fn frozen ->
          send(parent, {:preparing, self()})

          receive do
            :release -> prepare(frozen)
          end
        end
      )

    {scope, path} = project(dir)
    assert {:ok, %{ref: ref, id: id}} = Admission.inspect_source(scope, path, owner)
    assert :ok = Admission.authorize(ref, owner)
    assert_receive {:preparing, worker}
    monitor = Process.monitor(worker)
    assert :ok = Admission.revoke(id, owner)
    send(worker, :release)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}

    assert Admission.offers(scope.workspace, owner) == []
    assert Agent.get(loaded, & &1) == nil
  end

  @tag :tmp_dir
  test "replacement retires published results and rejects old offers and receipts", %{
    tmp_dir: dir
  } do
    {owner, _loaded} = owner()
    {scope, path} = project(dir)
    first = authorize(owner, scope, path)
    invocation = make_ref()
    assert {:ok, receipt} = Admission.reserve(first, scope.workspace, invocation, owner)
    assert {:ok, "Migration findings", []} = Admission.run(receipt, "DROP", owner)
    assert :ok = Admission.commit_findings(receipt, invocation, 14, owner)
    assert {:error, :obsolete_trial} = Admission.commit_findings(receipt, invocation, 15, owner)

    assert {:ok, late} = Admission.reserve(first, scope.workspace, invocation, owner)
    assert {:ok, "Migration findings", []} = Admission.run(late, "DROP", owner)
    source = write_source(dir, "TRUNCATE")
    assert :ok = Admission.saved(source, Source.digest(File.read!(source)), owner)
    assert_receive {:live_definition_retired, 14}
    assert_receive {:live_definition_notice, "Active review check:" <> _}

    assert [second] = Admission.offers(scope.workspace, owner)
    refute second.revision == first.revision

    assert {:error, :obsolete_trial} =
             Admission.reserve(first, scope.workspace, invocation, owner)

    assert {:error, :obsolete_trial} = Admission.commit_findings(late, invocation, 16, owner)

    assert :ok = Admission.restore(first.unit, owner)
    assert_receive {:live_definition_notice, "Active review check:" <> _}
    assert [%{revision: revision}] = Admission.offers(scope.workspace, owner)
    assert revision == first.revision
  end

  @tag :tmp_dir
  test "an invalid update leaves the previous offer callable", %{tmp_dir: dir} do
    {owner, _loaded} =
      owner(
        prepare: fn frozen ->
          with :ok <- Source.eligible(frozen), do: prepare(frozen)
        end
      )

    {scope, path} = project(dir)
    first = authorize(owner, scope, path)
    file = Path.join(dir, @source)
    File.write!(file, "defmodule Missing")
    assert :ok = Admission.saved(file, Source.digest(File.read!(file)), owner)
    assert_receive {:live_definition_notice, "Source revision was rejected" <> _}
    assert [^first] = Admission.offers(scope.workspace, owner)
  end

  @tag :tmp_dir
  test "an incomplete or aborted group never replaces the accepted revision", %{tmp_dir: dir} do
    {owner, _loaded} = owner()
    {scope, path} = project(dir)
    first = authorize(owner, scope, path)
    source = Path.join(dir, @source)
    assert {:ok, group} = Admission.begin_group(first.unit, [source], owner)
    assert {:error, :incomplete_save_group} = Admission.complete_group(first.unit, group, owner)

    assert {:error, :save_group_collecting} =
             Admission.saved(source, Source.digest(File.read!(source)), owner)

    write_source(dir, "TRUNCATE")

    assert :ok =
             Admission.group_member(
               first.unit,
               group,
               source,
               Source.digest(File.read!(source)),
               owner
             )

    assert :ok = Admission.abort_group(first.unit, group, owner)
    assert {:error, :stale_save_group} = Admission.complete_group(first.unit, group, owner)
    assert [^first] = Admission.offers(scope.workspace, owner)
  end

  @tag :tmp_dir
  test "a newly approved proposal cannot restore an artifact from a revoked grant", %{
    tmp_dir: dir
  } do
    result = start_supervised!({Agent, fn -> :ok end}, id: :probe_result)

    {owner, _loaded} =
      owner(
        invoke: fn _artifact, _text ->
          case Agent.get(result, & &1) do
            :ok -> {:ok, "Migration findings", []}
            :failed -> {:error, :check_failed}
          end
        end
      )

    {scope, path} = project(dir)
    previous = authorize(owner, scope, path)
    assert :ok = Admission.revoke(previous.unit, owner)
    Agent.update(result, fn _ -> :failed end)
    write_source(dir, "TRUNCATE")

    assert {:ok, %{ref: ref}} = Admission.inspect_source(scope, path, owner)
    assert :ok = Admission.authorize(ref, owner)
    assert_receive {:live_definition_notice, "Review check unavailable" <> _}
    assert Admission.offers(scope.workspace, owner) == []
    assert {:error, :no_predecessor} = Admission.restore(previous.unit, owner)
  end

  @tag :tmp_dir
  test "a duplicate group receipt invalidates explicit completion", %{tmp_dir: dir} do
    {owner, _loaded} = owner()
    {scope, path} = project(dir)
    first = authorize(owner, scope, path)
    source = Path.join(dir, @source)

    assert {:ok, group} = Admission.begin_group(first.unit, [source], owner)
    write_source(dir, "TRUNCATE")
    digest = Source.digest(File.read!(source))
    assert :ok = Admission.group_member(first.unit, group, source, digest, owner)

    assert {:error, :unexpected_or_duplicate_member} =
             Admission.group_member(first.unit, group, source, digest, owner)

    assert {:error, :invalid_save_group} = Admission.complete_group(first.unit, group, owner)
    assert [^first] = Admission.offers(scope.workspace, owner)
  end

  @tag :tmp_dir
  test "a drain deadline keeps an accepted revision and fences a result from the old epoch", %{
    tmp_dir: dir
  } do
    parent = self()

    {owner, _loaded} =
      owner(
        drain_deadline: 20,
        invoke: fn _artifact, text ->
          if text == "held" do
            send(parent, {:entered, self()})

            receive do
              :release -> :ok
            end
          end

          {:ok, "Migration findings", []}
        end
      )

    {scope, path} = project(dir)
    first = authorize(owner, scope, path)
    assert {:ok, receipt} = Admission.reserve(first, scope.workspace, make_ref(), owner)
    task = Task.async(fn -> Admission.run(receipt, "held", owner) end)
    assert_receive {:entered, worker}
    source = write_source(dir, "TRUNCATE")
    assert :ok = Admission.saved(source, Source.digest(File.read!(source)), owner)

    assert_receive {:live_definition_notice, "Active review check:" <> _}
    assert [reopened] = Admission.offers(scope.workspace, owner)
    assert reopened.revision == first.revision
    refute reopened.epoch == first.epoch
    send(worker, :release)
    assert {:error, :obsolete_trial} = Task.await(task)
  end

  @tag :tmp_dir
  test "recovery waits for a surviving installer and closes dispatch when its load cannot be proved settled",
       %{tmp_dir: dir} do
    parent = self()
    load_count = start_supervised!({Agent, fn -> 0 end}, id: :load_count)
    loaded = start_supervised!({Agent, fn -> nil end}, id: :loaded)
    journal = start_supervised!({Agent, fn -> %{} end}, id: :admission_journal)

    opts = [
      name: nil,
      journal:
        {fn -> Agent.get(journal, & &1) end,
         fn state -> Agent.update(journal, fn _ -> state end) end},
      prepare: &prepare/1,
      install: fn artifact ->
        count = Agent.get_and_update(load_count, fn count -> {count, count + 1} end)

        if count > 0 do
          send(parent, {:installing, self()})

          receive do
            :release -> :ok
          end
        end

        Agent.update(loaded, fn _ -> artifact end)
      end,
      loaded?: fn artifact -> Agent.get(loaded, &(&1 == artifact)) end,
      invoke: fn _artifact, _text -> {:ok, "Migration findings", []} end
    ]

    owner = start_supervised!({Admission, opts})
    {scope, path} = project(dir)
    first = authorize(owner, scope, path)
    source = write_source(dir, "TRUNCATE")
    assert :ok = Admission.saved(source, Source.digest(File.read!(source)), owner)
    assert_receive {:installing, installer}
    assert :ok = stop_supervised(Admission)
    restarted = start_supervised!({Admission, opts})
    assert Admission.offers(scope.workspace, restarted) == []
    assert Process.alive?(installer)
    send(installer, :release)

    assert_receive {:live_definition_notice,
                    "Review check unavailable (:unresolved_installation)"}

    assert Admission.offers(scope.workspace, restarted) == []
    assert {:error, :unresolved_installation} = Admission.restore(first.unit, restarted)
  end

  @tag :tmp_dir
  test "an interrupted first Try before preparation can be inspected and approved again", %{
    tmp_dir: dir
  } do
    parent = self()
    journal = start_supervised!({Agent, fn -> %{} end}, id: :pending_journal)
    loaded = start_supervised!({Agent, fn -> nil end}, id: :pending_loaded)
    {scope, path} = project(dir)

    store = fn units ->
      prior = Agent.get_and_update(journal, fn previous -> {previous, units} end)

      if map_size(prior) == 0 and Enum.any?(units, fn {_, unit} -> unit.granted? == :pending end) do
        send(parent, :try_journaled)

        receive do
          :release -> :ok
        end
      end
    end

    opts = [
      name: nil,
      journal: {fn -> Agent.get(journal, & &1) end, store},
      prepare: fn frozen ->
        send(parent, :prepare_started)
        prepare(frozen)
      end,
      install: fn artifact -> Agent.update(loaded, fn _ -> artifact end) end,
      loaded?: fn artifact -> Agent.get(loaded, &(&1 == artifact)) end,
      invoke: fn _artifact, _text -> {:ok, "Migration findings", []} end
    ]

    owner = start_supervised!({Admission, opts}, restart: :temporary)
    assert {:ok, %{ref: ref}} = Admission.inspect_source(scope, path, owner)
    _request = :gen_server.send_request(owner, {:authorize, ref})
    assert_receive :try_journaled
    monitor = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}

    restarted = start_supervised!({Admission, opts}, id: :restarted)
    assert Admission.offers(scope.workspace, restarted) == []
    assert_receive {:live_definition_notice, "Review check unavailable" <> _}
    refute_received :prepare_started
    assert authorize(restarted, scope, path).unit == path
    assert_receive :prepare_started
  end

  @tag :tmp_dir
  test "a newer completed save supersedes preparation already in flight", %{tmp_dir: dir} do
    parent = self()
    count = start_supervised!({Agent, fn -> 0 end}, id: :prepare_count)

    {owner, loaded} =
      owner(
        prepare: fn frozen ->
          if Agent.get_and_update(count, fn n -> {n, n + 1} end) == 1 do
            send(parent, {:held_preparation, self()})

            receive do
              :release -> :ok
            end
          end

          prepare(frozen)
        end
      )

    {scope, path} = project(dir)
    first = authorize(owner, scope, path)
    file = write_source(dir, "TRUNCATE")
    assert :ok = Admission.saved(file, Source.digest(File.read!(file)), owner)
    assert_receive {:held_preparation, worker}
    monitor = Process.monitor(worker)

    file = write_source(dir, "ALTER")
    assert :ok = Admission.saved(file, Source.digest(File.read!(file)), owner)
    assert_receive {:live_definition_notice, "Active review check:" <> _}
    assert [latest] = Admission.offers(scope.workspace, owner)
    refute latest.revision == first.revision

    send(worker, :release)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
    assert [^latest] = Admission.offers(scope.workspace, owner)
    assert Agent.get(loaded, & &1.revision) == latest.revision
  end

  @tag :tmp_dir
  test "recovery restores the verified predecessor if the owner dies during candidate validation",
       %{tmp_dir: dir} do
    parent = self()
    {scope, path} = project(dir)
    probes = start_supervised!({Agent, fn -> 0 end}, id: :probe_count)

    {owner, loaded, opts} =
      restartable_owner(
        invoke: fn _, _ ->
          if Agent.get_and_update(probes, fn n -> {n, n + 1} end) == 1 do
            send(parent, {:validating, self()})

            receive do
              :release -> :ok
            end
          end

          {:ok, "Migration findings", []}
        end
      )

    first = authorize(owner, scope, path)
    file = write_source(dir, "TRUNCATE")
    assert :ok = Admission.saved(file, Source.digest(File.read!(file)), owner)
    assert_receive {:validating, probe}
    assert Admission.offers(scope.workspace, owner) == []
    refute Agent.get(loaded, & &1.revision) == first.revision

    probe_monitor = Process.monitor(probe)
    restarted = restart_owner(owner, opts)
    assert_receive {:DOWN, ^probe_monitor, :process, ^probe, :killed}
    assert_receive {:live_definition_notice, "Active review check:" <> _}
    assert [restored] = Admission.offers(scope.workspace, restarted)
    assert restored.revision == first.revision
    refute restored.epoch == first.epoch
    assert Agent.get(loaded, & &1.revision) == first.revision
  end

  @tag :tmp_dir
  test "recovery verifies an accepted revision when the owner dies before announcing it", %{
    tmp_dir: dir
  } do
    parent = self()
    {scope, path} = project(dir)

    {owner, loaded, opts} =
      restartable_owner(
        after_journal: fn previous, current ->
          prior = get_in(previous, [path, :active])
          next = get_in(current, [path, :active])

          if prior != nil and next != nil and prior.revision != next.revision do
            send(parent, {:accepted_before_announcement, next.revision})

            receive do
              :release -> :ok
            end
          end
        end
      )

    first = authorize(owner, scope, path)
    file = write_source(dir, "TRUNCATE")
    assert :ok = Admission.saved(file, Source.digest(File.read!(file)), owner)
    assert_receive {:accepted_before_announcement, accepted}
    refute_received {:live_definition_notice, "Active review check:" <> _}
    assert Agent.get(loaded, & &1.revision) == accepted

    restarted = restart_owner(owner, opts)
    assert_receive {:live_definition_notice, "Active review check:" <> _}
    assert [%{revision: ^accepted, epoch: epoch}] = Admission.offers(scope.workspace, restarted)
    refute epoch == first.epoch
  end

  @tag :tmp_dir
  test "recovery verifies a reloaded predecessor after interruption before verification", %{
    tmp_dir: dir
  } do
    parent = self()
    {scope, path} = project(dir)
    probes = start_supervised!({Agent, fn -> 0 end}, id: :restore_probe_count)

    {owner, loaded, opts} =
      restartable_owner(
        invoke: fn _, _ ->
          case Agent.get_and_update(probes, fn n -> {n, n + 1} end) do
            1 -> {:error, :check_failed}
            _other -> {:ok, "Migration findings", []}
          end
        end,
        after_journal: fn previous, current ->
          prior = get_in(previous, [path, :installer])
          next = get_in(current, [path, :installer])

          if match?(%{kind: :restore, result: :pending}, prior) and
               match?(%{kind: :restore, result: :ok}, next) do
            send(parent, :predecessor_reloaded)

            receive do
              :release -> :ok
            end
          end
        end
      )

    first = authorize(owner, scope, path)
    file = write_source(dir, "TRUNCATE")
    assert :ok = Admission.saved(file, Source.digest(File.read!(file)), owner)
    assert_receive :predecessor_reloaded
    assert Agent.get(loaded, & &1.revision) == first.revision

    restarted = restart_owner(owner, opts)
    assert_receive {:live_definition_notice, "Active review check:" <> _}
    assert [%{revision: revision, epoch: epoch}] = Admission.offers(scope.workspace, restarted)
    assert revision == first.revision
    refute epoch == first.epoch
  end

  defp restartable_owner(opts) do
    loaded = start_supervised!({Agent, fn -> nil end}, id: :restart_loaded)
    journal = start_supervised!({Agent, fn -> %{} end}, id: :restart_journal)
    {after_journal, opts} = Keyword.pop(opts, :after_journal, fn _, _ -> :ok end)

    defaults = [
      name: nil,
      journal:
        {fn -> Agent.get(journal, & &1) end,
         fn units ->
           previous = Agent.get_and_update(journal, fn prior -> {prior, units} end)
           after_journal.(previous, units)
         end},
      prepare: &prepare/1,
      install: fn artifact -> Agent.update(loaded, fn _ -> artifact end) end,
      loaded?: fn artifact -> Agent.get(loaded, &(&1 == artifact)) end,
      invoke: fn _artifact, _text -> {:ok, "Migration findings", []} end
    ]

    opts = Keyword.merge(defaults, opts)
    {start_supervised!({Admission, opts}, restart: :temporary), loaded, opts}
  end

  defp restart_owner(owner, opts) do
    monitor = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
    start_supervised!({Admission, opts}, id: :restarted)
  end

  @tag :tmp_dir
  test "the exact reader does not traverse a substituted directory link", %{tmp_dir: dir} do
    actual = Path.join(dir, "real")
    File.mkdir_p!(actual)
    {:ok, actual} = Minga.Project.Root.canonical_path(actual)
    path = Path.join(actual, "check.ex")
    File.write!(path, "reachable through the verified path")
    substitute = Path.join(Path.dirname(actual), "link")
    File.ln_s!(actual, substitute)

    assert {:ok, "reachable through the verified path"} =
             Minga.SecureFile.read_exact_path(path, 100)

    assert {:error, _reason} =
             Minga.SecureFile.read_exact_path(Path.join(substitute, "check.ex"), 100)
  end

  @tag :tmp_dir
  test "real isolated compilation verifies the declared inventory without loading it", %{
    tmp_dir: dir
  } do
    {_scope, path} = project(dir)
    assert {:ok, declaration} = Source.read(path)
    assert {:ok, frozen} = Source.freeze(declaration)
    assert {:ok, artifact} = Artifact.prepare(frozen)
    assert artifact.revision == frozen.revision
    refute Artifact.loaded?(artifact)
  end

  defp project(dir) do
    File.mkdir_p!(dir)
    {:ok, dir} = Minga.Project.Root.canonical_path(dir)
    write_source(dir, "DROP")
    path = Path.join(dir, "check.review.json")

    manifest = %{
      "kind" => "buffer_check",
      "command" => "migration_findings",
      "description" => "Check migration for destructive SQL",
      "files" => [@source],
      "modules" => [@module],
      "entry" => [@module, "check", 1]
    }

    File.write!(path, JSON.encode!(manifest))

    {%{editor: self(), session: self(), workspace: dir, origin: "Disposable test conversation"},
     path}
  end

  defp write_source(dir, needle) do
    file = Path.join(dir, @source)

    File.write!(file, """
    defmodule Minga.LiveDefinition.Units.AdmissionFixture do
      def check(text) do
        rows =
          text
          |> String.split("\\n", [])
          |> Enum.with_index()
          |> Enum.filter(fn {line, _row} -> String.contains?(line, "#{needle}") end)
          |> Enum.map(fn {_line, row} -> %{line: row, column: 0, message: "#{needle}"} end)
        {:ok, "Migration findings", rows}
      end
    end
    """)

    file
  end

  defp owner(opts \\ []) do
    loaded = start_supervised!({Agent, fn -> nil end})
    journal = start_supervised!({Agent, fn -> %{} end}, id: :admission_journal)

    defaults = [
      name: nil,
      journal:
        {fn -> Agent.get(journal, & &1) end,
         fn state -> Agent.update(journal, fn _ -> state end) end},
      prepare: &prepare/1,
      install: fn artifact -> Agent.update(loaded, fn _previous -> artifact end) end,
      loaded?: fn artifact -> Agent.get(loaded, &(&1 == artifact)) end,
      invoke: fn _artifact, _text -> {:ok, "Migration findings", []} end
    ]

    {start_supervised!({Admission, Keyword.merge(defaults, opts)}), loaded}
  end

  defp prepare(frozen),
    do: {:ok, %Artifact{entry: {__MODULE__, :fake}, modules: [], revision: frozen.revision}}

  defp authorize(owner, scope, path) do
    assert {:ok, %{ref: ref, eligibility: :ok}} = Admission.inspect_source(scope, path, owner)
    assert :ok = Admission.authorize(ref, owner)
    assert_receive {:live_definition_notice, "Active review check:" <> _}
    assert [offer] = Admission.offers(scope.workspace, owner)
    offer
  end
end
