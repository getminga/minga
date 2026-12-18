defmodule Minga.Storyboard.InstallOutputDrawerTest do
  use ExUnit.Case, async: true

  import Minga.Test.Storyboard.Assertions

  alias Minga.Test.Storyboard.Explorer
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session

  @moduletag :storyboard
  @id "settings.extensions.install_output"

  @tag scenario: @id
  test "r retries a failed install: the drawer starts a new run that follows the installer and offers no retry" do
    entry = Registry.fetch!(@id)

    Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
      failed = Session.model(session).ui.install_output_drawer

      retried = session |> Session.press("r") |> Session.model()
      drawer = retried.ui.install_output_drawer

      assert drawer.offer > failed.offer
      assert drawer.name == "minga_knowledge_graph"
      assert drawer.stage in [:waiting, :resolving]
      assert drawer.hints == [{:close, "q", "close"}]
      assert {drawer.count, drawer.first_id} == {0, 1}
      assert {drawer.marked, drawer.selected, drawer.follow?} == {nil, nil, true}
      assert_focus(retried, :install_output)
    end)
  end

  @tag scenario: @id
  test "clicks select a line by id, retry the failed run, and close the drawer whatever its offer" do
    entry = Registry.fetch!(@id)

    Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
      %{offer: offer} = Session.model(session).ui.install_output_drawer

      selected =
        session
        |> Session.click({:gui_action, {:install_output_drawer_action, offer, {:select, 1}}})
        |> Session.model()

      assert selected.ui.install_output_drawer.selected == 1

      # A retry or a select aimed at another run is ignored.
      stale =
        session
        |> Session.click({:gui_action, {:install_output_drawer_action, offer + 1_000, :retry}})
        |> Session.click(
          {:gui_action, {:install_output_drawer_action, offer + 1_000, {:select, 2}}}
        )
        |> Session.model()

      assert stale.ui.install_output_drawer.offer == offer
      assert stale.ui.install_output_drawer.selected == 1

      retried =
        session
        |> Session.click({:gui_action, {:install_output_drawer_action, offer, :retry}})
        |> Session.model()

      %{offer: run} = retried.ui.install_output_drawer
      assert run > offer

      # A close is honoured even for a run the frontend no longer shows.
      closed =
        session
        |> Session.click({:gui_action, {:install_output_drawer_action, offer, :close}})
        |> Session.model()

      assert closed.ui.install_output_drawer.offer == 0
      assert_focus(closed, :editor)
    end)
  end

  @tag scenario: @id
  test "q closes the drawer and gives the keyboard back to the file" do
    entry = Registry.fetch!(@id)

    Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
      model = session |> Session.press("q") |> Session.model()
      assert model.ui.install_output_drawer.offer == 0
      assert_focus(model, :editor)
    end)
  end

  @tag scenario: @id
  test "y copies the selected line and there is no search" do
    entry = Registry.fetch!(@id)

    Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
      # The clipboard write itself is asynchronous; the echo says the selected line was copied.
      {copied, _log} =
        ExUnit.CaptureLog.with_log(fn -> session |> Session.press("y") |> Session.model() end)

      assert copied.echo == "Copied the line"
      assert copied.ui.install_output_drawer.offer > 0

      # `/` is not bound in the drawer: it neither searches nor reaches the file.
      searched = session |> Session.press("/") |> Session.model()
      assert searched.ui.install_output_drawer.offer > 0
      assert_focus(searched, :install_output)
    end)
  end
end
