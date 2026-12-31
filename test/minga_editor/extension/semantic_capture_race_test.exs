defmodule MingaEditor.Extension.SemanticCaptureRaceTest do
  # OTP's interpreter changes module execution VM-wide, so only the private peer uses it.
  use ExUnit.Case, async: false

  # Mix omits the debugger from its application code path; the bare OTP peer has it.
  @compile {:no_warn_undefined, :int}

  alias Minga.Extension.Publication
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Text
  alias MingaEditor.Agent.SemanticUI.Registry
  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.State.{ExtensionSurfaces, Windows}
  alias MingaEditor.{State, Viewport, Window, WindowTree}

  for read <- [:visible_panels, :transcript] do
    @read read
    test "replacement during #{@read} keeps the last coherent capture until the next wake" do
      {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io, args: [~c"+S", ~c"2:2"]})

      try do
        :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
        {:ok, _apps} = :peer.call(peer, :application, :ensure_all_started, [:elixir])
        receive_timeout = Application.fetch_env!(:ex_unit, :assert_receive_timeout)

        :ok =
          :peer.call(peer, ExUnit, :start, [
            [autorun: false, assert_receive_timeout: receive_timeout]
          ])

        :peer.call(peer, Code, :require_file, [__ENV__.file])
        assert :ok = :peer.call(peer, __MODULE__, :assert_replacement_race, [@read], :infinity)
      after
        :peer.stop(peer)
      end
    end
  end

  @doc "Runs one publication interleaving in the isolated OTP peer."
  @spec assert_replacement_race(:visible_panels | :transcript) :: :ok
  def assert_replacement_race(read) do
    {:ok, owner} = Publication.start_link(name: nil)
    {:ok, host} = Publication.host(owner)
    :ok = Publication.attach(host, self())
    chat = Window.new_agent_chat(1, "fixture-chat", Viewport.new(24, 80), nil)

    state = %State{
      workspace: %Workspace{windows: Windows.new(WindowTree.new(1), 1, 2, %{1 => chat})},
      extension_surfaces: ExtensionSurfaces.new(panel_publication: host)
    }

    publish(host, {"Original", "Original"})
    await_publication(host)
    captured = PanelOffers.capture(state)
    {[original], binding, {_, [{note_id, {:system, "Original", :warning}}]}} = view(captured)

    # Both families need a lookup. Replace only the paused family so the
    # other family's fence cannot mask a missing check in this one.
    publish(host, {"Intermediate", "Intermediate"})
    await_publication(host)

    {dashboard, note} =
      case read do
        :visible_panels -> {"Replaced", "Intermediate"}
        :transcript -> {"Intermediate", "Replaced"}
      end

    raced = replace_during_read(read, captured, fn -> publish(host, {dashboard, note}) end)
    assert view(raced) == view(captured)

    await_publication(host)

    assert {[replaced], {_, offers}, {_, [{^note_id, {:system, ^note, :warning}}]}} =
             raced |> PanelOffers.capture() |> view()

    assert original.card_id == replaced.card_id
    assert original.offer != replaced.offer
    assert [%Text{text: ^dashboard}] = replaced.panel.content
    assert [%{action_id: "refresh", label: label}] = replaced.actions
    assert label == "Refresh #{dashboard}"
    {_, original_offers} = binding
    assert Map.keys(original_offers) == [original.offer]
    assert Map.keys(offers) == [replaced.offer]
    :ok
  end

  @doc "Notifies the test controller when OTP has paused the selected reader."
  @spec breakpoint_hit(pid(), pid()) :: {:publication_read_paused, pid()}
  def breakpoint_hit(reader, controller), do: send(controller, {:publication_read_paused, reader})

  defp replace_during_read(read, captured, replace) do
    assert {:module, Publication} = :int.i(Publication)
    :ok = :int.break_in(Publication, read, 1)
    :ok = :int.auto_attach([:break], {__MODULE__, :breakpoint_hit, [self()]})

    try do
      %Task{pid: reader} = attempt = Task.async(fn -> PanelOffers.capture(captured) end)
      assert_receive {:publication_read_paused, ^reader}

      try do
        :ok = replace.()
      after
        :ok = :int.del_break_in(Publication, read, 1)
        :ok = :int.continue(reader)
      end

      Task.await(attempt, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
    after
      :int.auto_attach(false)
      :int.n(Publication)
      :int.stop()
    end
  end

  defp publish(host, {dashboard, note}) do
    :ok =
      Registry.register_many(host, {:bundle, :semantic_race}, [
        %{
          id: "checks",
          surface: :dashboard_section,
          payload: [%Text{text: dashboard}],
          actions: [
            %{
              id: "refresh",
              label: "Refresh #{dashboard}",
              editor_action: {:select_register, "a"}
            }
          ]
        },
        %{id: "checks", surface: :transcript_enrichment, payload: {:system, note, :warning}}
      ])
  end

  defp await_publication(%Publication{epoch: epoch}),
    do: assert_receive({:extension_publication_changed, ^epoch})

  defp view(state),
    do:
      {PanelOffers.cards(state), PanelOffers.frame_binding(state), PanelOffers.transcript(state)}
end
