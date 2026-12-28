defmodule Minga.Storyboard.InstallOutputDrawerTest do
  use ExUnit.Case, async: true

  import Minga.Test.Storyboard.Assertions

  alias Minga.Test.Storyboard.{Explorer, Model, Registry, Session}

  @moduletag :storyboard
  @id "settings.extensions.install_output"

  @tag scenario: @id
  test "r retries a failed install: the drawer starts a new run that follows the installer and offers no retry" do
    entry = Registry.fetch!(@id)

    Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
      failed = Model.install_output_drawer(Session.model(session))

      retried = session |> Session.press("r") |> Session.model()
      drawer = Model.install_output_drawer(retried)

      assert drawer.offer > failed.offer
      assert drawer.title == "minga_knowledge_graph"
      assert drawer.status in [:waiting, :working]

      assert Enum.map(drawer.controls, &{&1.action_id, &1.key, &1.label}) == [
               {"close", "q", "close"}
             ]

      {:install_output, source} = drawer.rows
      assert {source.count, source.first_id} == {0, 1}
      assert {drawer.marked_id, drawer.selected_id} == {0, 0}
      assert Bitwise.band(drawer.flags, 0x08) != 0
      assert_focus(retried, :install_output)
    end)
  end

  @tag scenario: @id
  test "clicks select a line by id, retry the failed run, and close the drawer whatever its offer" do
    entry = Registry.fetch!(@id)

    Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
      %{offer: offer} = Model.install_output_drawer(Session.model(session))

      selected =
        session
        |> Session.click({:gui_action, {:surface_action, 3, offer, "select", 1}})
        |> Session.model()

      assert Model.install_output_drawer(selected).selected_id == 1

      # A retry or a select aimed at another run is ignored.
      stale =
        session
        |> Session.click({:gui_action, {:surface_action, 3, offer + 1_000, "retry", 0}})
        |> Session.click({:gui_action, {:surface_action, 3, offer + 1_000, "select", 2}})
        |> Session.model()

      assert Model.install_output_drawer(stale).offer == offer
      assert Model.install_output_drawer(stale).selected_id == 1

      retried =
        session
        |> Session.click({:gui_action, {:surface_action, 3, offer, "retry", 0}})
        |> Session.model()

      %{offer: run} = Model.install_output_drawer(retried)
      assert run > offer

      # A close is honoured even for a run the frontend no longer shows.
      closed =
        session
        |> Session.click({:gui_action, {:surface_action, 3, offer, "close", 0}})
        |> Session.model()

      assert Model.install_output_drawer(closed) == nil
      assert_focus(closed, :editor)
    end)
  end

  @tag scenario: @id
  test "q closes the drawer and gives the keyboard back to the file" do
    entry = Registry.fetch!(@id)

    Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
      model = session |> Session.press("q") |> Session.model()
      assert Model.install_output_drawer(model) == nil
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
      assert Model.install_output_drawer(copied).offer > 0

      # `/` is not bound in the drawer: it neither searches nor reaches the file.
      searched = session |> Session.press("/") |> Session.model()
      assert Model.install_output_drawer(searched).offer > 0
      assert_focus(searched, :install_output)
    end)
  end
end
