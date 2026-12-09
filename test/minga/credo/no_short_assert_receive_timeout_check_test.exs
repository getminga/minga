Code.require_file("credo/checks/no_short_assert_receive_timeout_check.exs")

defmodule Minga.Credo.NoShortAssertReceiveTimeoutCheckTest do
  use Credo.Test.Case, async: true

  alias Minga.Credo.NoShortAssertReceiveTimeoutCheck

  @moduletag :credo
  @file_path "test/example_test.exs"

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  test "reports a literal timeout below the suite default" do
    """
    defmodule ExampleTest do
      test "waits" do
        assert_receive {:done, _}, 5_000
      end
    end
    """
    |> check()
    |> assert_issue(fn issue ->
      assert issue.line_no == 3
      assert issue.trigger == "assert_receive"
      assert issue.message =~ "waits 5000 ms, below the suite default of 30000 ms"
    end)
  end

  test "reports a short timeout held in a module attribute, a message form and the remote form" do
    """
    defmodule ExampleTest do
      @event_timeout 2_000

      test "waits" do
        assert_receive :ready, @event_timeout
        assert_receive :done, 1_000, "never finished"
        ExUnit.Assertions.assert_receive({:done, _}, 500)
      end
    end
    """
    |> check()
    |> assert_issues(fn issues ->
      assert issues |> Enum.map(& &1.line_no) |> Enum.sort() == [5, 6, 7]
    end)
  end

  test "reports a timeout on a continuation line at the call's line" do
    """
    defmodule ExampleTest do
      test "waits" do
        assert_receive {:agent_event, ^session,
                        {:status_changed, :idle}},
                       2_000
      end
    end
    """
    |> check()
    |> assert_issue(fn issue -> assert issue.line_no == 3 end)
  end

  test "allows the default, the configured default, long waits, refute_receive and unresolved values" do
    """
    defmodule ExampleTest do
      @long 60_000

      test "waits" do
        assert_receive :ready
        assert_receive :ready, 30_000
        assert_receive :ready, @long
        assert_receive :ready, :infinity
        assert_receive :done, Application.fetch_env!(:ex_unit, :assert_receive_timeout), "never finished"
        assert_receive :done, timeout
        refute_receive :late, 50
      end
    end
    """
    |> check()
    |> refute_issues()
  end

  test "ignores files outside test directories" do
    """
    assert_receive :ready, 100
    """
    |> check([], "lib/example.ex")
    |> refute_issues()
  end

  test "follows a configured default" do
    """
    assert_receive :ready, 5_000
    """
    |> check(min_timeout: 5_000)
    |> refute_issues()
  end

  defp check(source, params \\ [], filename \\ @file_path) do
    source
    |> to_source_file(filename)
    |> run_check(NoShortAssertReceiveTimeoutCheck, params)
  end
end
