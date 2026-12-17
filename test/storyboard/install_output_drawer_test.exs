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
      assert drawer.title == "minga_knowledge_graph"
      assert drawer.state in [:waiting, :working]
      assert drawer.hints == [{"q", "close"}]
      assert drawer.lines == {}
      assert {drawer.failing, drawer.cursor, drawer.follow?} == {nil, nil, true}
      assert_focus(retried, :install_output)
    end)
  end

  @tag scenario: @id
  test "clicks put the cursor on a line, retry the failed run, and close the drawer" do
    entry = Registry.fetch!(@id)

    Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
      %{offer: offer} = Session.model(session).ui.install_output_drawer

      selected =
        session
        |> Session.click({:gui_action, {:install_output_drawer_action, offer, {:select, 0}}})
        |> Session.model()

      assert selected.ui.install_output_drawer.cursor == 1

      stale =
        session
        |> Session.click({:gui_action, {:install_output_drawer_action, offer + 1_000, :close}})
        |> Session.model()

      assert stale.ui.install_output_drawer.offer == offer

      retried =
        session
        |> Session.click({:gui_action, {:install_output_drawer_action, offer, :retry}})
        |> Session.model()

      %{offer: run} = retried.ui.install_output_drawer
      assert run > offer

      closed =
        session
        |> Session.click({:gui_action, {:install_output_drawer_action, run, :close}})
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
end
