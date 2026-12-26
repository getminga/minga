defmodule MingaEditor.Onboarding.OAuthCancellationTest do
  use ExUnit.Case, async: true

  import MingaEditor.RenderPipeline.TestHelpers, only: [base_state: 1]

  alias Minga.Test.Call
  alias MingaAgent.Credentials.Secret
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.Onboarding.OAuthOwner
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State.Onboarding

  test "a timed-out cancel stays pending until the OAuth owner publishes its commit outcome" do
    caller = self()

    write_fun = fn _secret, _path ->
      send(caller, {:commit_entered, self()})

      receive do
        :release_commit -> :ok
      end
    end

    {:ok, owner} =
      OAuthOwner.start_link(
        oauth_path: Path.join(tmp_dir(), "oauth.json"),
        write_fun: write_fun,
        editor_pid: self()
      )

    initial = base_state(rendering: :disabled)
    st = open_step3(initial, oauth_owner: owner)
    {:ok, ref} = OAuthOwner.begin(owner, self())
    st_waiting = put_onboarding(st, Onboarding.set_oauth_waiting(current_onboarding(st), ref))

    commit_task =
      Task.async(fn ->
        OAuthOwner.commit_oauth(owner, ref, Secret.new(%{access: "slow-auth-ok"}))
      end)

    assert_receive {:commit_entered, owner_pid}

    # The owner is still writing, so Cancel stops waiting for a reply without removing the queued request.
    st_cancelling = OnboardingCommands.oauth_cancel(st_waiting, 0)
    assert current_onboarding(st_cancelling).oauth_status == :waiting
    assert current_onboarding(st_cancelling).oauth_ref == ref
    assert current_onboarding(st_cancelling).oauth_error =~ "Cancelling"

    # Release commit; OAuthOwner sends {:onboarding_oauth_outcome, ref, :ok} directly.
    send(owner_pid, :release_commit)
    assert :ok = Task.await(commit_task, Call.timeout())
    assert_receive {:onboarding_oauth_outcome, ^ref, :ok}

    st_signed_in = OnboardingCommands.handle_oauth_result(st_cancelling, ref, :ok)
    assert current_onboarding(st_signed_in).oauth_status == :signed_in
  end

  test "an OAuth owner exit resolves the waiting attempt" do
    initial = base_state(rendering: :disabled)

    {:ok, dying_owner} =
      GenServer.start(OAuthOwner,
        oauth_path: Path.join(tmp_dir(), "dying_oauth.json"),
        editor_pid: self()
      )

    st_dying =
      open_step3(initial, oauth_owner: dying_owner)
      |> OnboardingCommands.oauth_start(
        oauth_flow_fun: fn _opts ->
          receive do
            {:connection_cancelled, _r} -> {:error, :cancelled}
          end
        end
      )

    mon = current_onboarding(st_dying).oauth_owner_monitor
    assert is_reference(mon)
    assert current_onboarding(st_dying).oauth_status == :waiting

    Process.exit(dying_owner, :kill)
    assert_receive {:DOWN, ^mon, :process, ^dying_owner, :killed}

    assert {:handled, st_failed} =
             OnboardingCommands.handle_oauth_owner_down(st_dying, mon, :killed)

    assert current_onboarding(st_failed).oauth_status == :failed
    assert current_onboarding(st_failed).oauth_error =~ "stopped unexpectedly"
    assert current_onboarding(st_failed).oauth_owner == nil
  end

  defp open_step3(state, opts) do
    dir = tmp_dir()

    OnboardingCommands.open(state,
      origin: :setup,
      steps: [:keys, :appearance, :ai],
      credential_opts: [config_dir: dir],
      config_path: Path.join(dir, "config.exs"),
      gui_settings_path: Path.join(dir, "gui_settings.exs"),
      oauth_path: Path.join(dir, "oauth.json"),
      oauth_owner: Keyword.fetch!(opts, :oauth_owner),
      probe_async?: false
    )
  end

  defp put_onboarding(state, onboarding),
    do: ModalWorkflow.transition(state, {:onboarding, onboarding})

  defp current_onboarding(%{shell_runtime: %{state: %{modal: {:onboarding, onboarding}}}}),
    do: onboarding

  defp tmp_dir, do: Minga.Test.TempDir.create!()
end
