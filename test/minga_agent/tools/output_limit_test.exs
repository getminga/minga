defmodule MingaAgent.Tools.OutputLimitTest do
  use ExUnit.Case, async: true

  alias Minga.Test.FakeCommand
  alias MingaAgent.Tools.OutputLimit
  alias MingaAgent.Tools.OutputLimit.Result
  alias MingaAgent.Tools.SandboxPolicy

  # The command never starts: a fake backend reports only the output, exit and timeout each test sends it.
  # Whether the OS really kills the producer is proven in `OutputLimitProcessTest`.
  defp collect(events, opts) do
    id = make_ref()
    FakeCommand.script(id, events)
    {:ok, policy} = SandboxPolicy.for_workspace(Minga.Test.TempDir.create!())

    opts =
      opts
      |> Keyword.put_new(:sandbox, policy)
      |> Keyword.put(:command_backend, FakeCommand.backend(id))

    {OutputLimit.collect_command("/bin/producer", ["arg"], opts), id}
  end

  test "UTF-8 preview keeps the valid prefix before invalid or split binary bytes" do
    assert OutputLimit.utf8_prefix("a€b", 3) == "a"
    assert OutputLimit.utf8_prefix("a€b", 4) == "a€"
    assert OutputLimit.utf8_prefix(<<255>> <> String.duplicate("x", 51_200), 51_200) == ""
    assert OutputLimit.utf8_prefix("before" <> <<255>> <> "after", 100) == "before"
  end

  describe "collect_command/3" do
    test "a command that exits keeps all its output with its exit status, and is not stopped" do
      {result, id} = collect([{:data, "abc"}, {:data, "def"}, {:exit_status, 42}], max_bytes: 16)

      assert %Result{output: "abcdef", status: 42, capture: :complete} = result
      assert_received {:fake_command, ^id, :started, %{args: args}}
      assert "arg" in args
      refute_received {:fake_command, ^id, :stopped}
    end

    test "starts the command in the requested directory with stderr merged" do
      {_result, id} = collect([{:exit_status, 0}], cd: "/work", stderr_to_stdout: true)

      assert_received {:fake_command, ^id, :started, %{opts: opts}}
      assert opts[:cd] == "/work"
      assert opts[:stderr_to_stdout] == true
    end

    test "keeps an incomplete UTF-8 prefix valid when the cap splits a codepoint" do
      {result, id} = collect([{:data, <<0xE2>>}, {:data, <<0x82, 0xAC>>}], max_bytes: 1)

      assert %Result{
               output: output,
               status: :terminated,
               capture: {:incomplete, :capture_byte_limit}
             } = result

      assert String.valid?(output)
      assert_received {:fake_command, ^id, :stopped}
    end

    test "stops the producer and reports an incomplete capture at the byte allowance" do
      {result, id} = collect([{:data, "abcdef"}, {:exit_status, 42}], max_bytes: 3)

      assert %Result{
               output: "abc",
               status: :terminated,
               capture: {:incomplete, :capture_byte_limit}
             } =
               result

      assert_received {:fake_command, ^id, :stopped}
    end

    test "at the deadline it stops the producer, reports a timeout and keeps the output it had" do
      {result, id} = collect([{:data, "partial"}, :timeout], max_bytes: 64)

      assert %Result{output: "partial", status: :timeout, capture: {:incomplete, :timeout}} =
               result

      assert_received {:fake_command, ^id, :stopped}
    end

    test "a producer that never wrote anything times out with empty output" do
      {result, id} = collect([:timeout], max_bytes: 16)

      assert %Result{output: "", status: :timeout, capture: {:incomplete, :timeout}} = result
      assert_received {:fake_command, ^id, :stopped}
    end
  end
end
