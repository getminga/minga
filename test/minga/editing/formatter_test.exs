defmodule Minga.Editing.FormatterTest do
  # Runs formatter commands as real OS processes.
  use ExUnit.Case, async: false

  @moduletag :heavy
  @moduletag :tmp_dir
  @moduletag timeout: 60_000

  alias Minga.Editing.Formatter
  alias Minga.Editing.Formatter.Failure
  alias Minga.Editing.Formatter.Result

  @fixture Path.expand("../../fixtures/formatter_stream_fixture.sh", __DIR__)

  test "a relative formatter command resolves against the requested project directory", %{
    tmp_dir: dir
  } do
    project = Path.join(dir, "project")
    other = Path.join(dir, "another project")
    File.mkdir!(project)
    File.mkdir!(other)
    File.write!(Path.join(project, "fmt.sh"), "cat\necho formatted in the project\n")

    assert {:ok, %Result{content: "x\nformatted in the project\n"}} =
             Formatter.format("x\n", "/bin/sh ./fmt.sh", directory: project, tmp_dir: dir)

    assert {:error, %Failure{}} =
             Formatter.format("x\n", "/bin/sh ./fmt.sh", directory: other, tmp_dir: dir)
  end

  describe "format/3" do
    test "passes content through a command and returns output", %{tmp_dir: dir} do
      assert {:ok, %Result{content: "hello\n", diagnostics: ""}} =
               Formatter.format("hello\n", "cat", tmp_dir: dir)
    end

    test "returns error for non-zero exit code", %{tmp_dir: dir} do
      assert {:error, %Failure{exit_code: 1, stdout: "", stderr: ""}} =
               Formatter.format("input", "false", tmp_dir: dir)
    end

    test "returns error for nonexistent command", %{tmp_dir: dir} do
      assert {:error, %Failure{exit_code: 127, stdout: "", stderr: detail}} =
               Formatter.format("input", "./nonexistent-formatter", directory: dir, tmp_dir: dir)

      assert detail =~ "./nonexistent-formatter"
    end

    test "handles multi-argument commands", %{tmp_dir: dir} do
      assert {:ok, %Result{content: output, diagnostics: ""}} =
               Formatter.format("hello world\n", "tr a-z A-Z", tmp_dir: dir)

      assert output == "HELLO WORLD\n"
    end

    test "keeps successful stdout and stderr separate in both write orders", %{tmp_dir: dir} do
      for order <- ["stdout-first", "stderr-first"] do
        assert {:ok,
                %Result{
                  content: "formatted:original\n",
                  diagnostics: "formatter warning: optional setting ignored\n"
                }} =
                 Formatter.format("original\n", fixture_command(order, "success"), tmp_dir: dir)
      end
    end

    test "redirects every command in a compound formatter into its corresponding stream", %{
      tmp_dir: dir
    } do
      command = "printf 'prefix:'; printf 'compound warning\\n' >&2; cat"

      assert {:ok, %Result{content: "prefix:original\n", diagnostics: "compound warning\n"}} =
               Formatter.format("original\n", command, tmp_dir: dir)
    end

    test "preserves empty successful stdout as the formatted document", %{tmp_dir: dir} do
      assert {:ok, %Result{content: "", diagnostics: "formatter warning: empty result\n"}} =
               Formatter.format("original\n", fixture_command("stderr-first", "empty"),
                 tmp_dir: dir
               )
    end

    test "uses separate diagnostics for a failing exit", %{tmp_dir: dir} do
      assert {:error, %Failure{} = failure} =
               Formatter.format("original\n", fixture_command("stdout-first", "failure"),
                 tmp_dir: dir
               )

      assert failure.exit_code == 7
      assert failure.stdout == "partial formatter output\n"
      assert failure.stderr == "formatter failed: invalid source\n"

      assert Failure.message(failure) ==
               "Formatter exited with code 7: formatter failed: invalid source\nstdout: partial formatter output"
    end

    test "drains stdout and stderr larger than a pipe buffer in both write orders", %{
      tmp_dir: dir
    } do
      for order <- ["stdout-first", "stderr-first"] do
        assert {:ok, %Result{} = result} =
                 Formatter.format("original\n", fixture_command(order, "large"), tmp_dir: dir)

        assert result.content == String.duplicate("o", 131_072)
        assert result.diagnostics == String.duplicate("e", 131_072)
      end
    end

    test "removes its temporary workspace after success and failure", %{tmp_dir: dir} do
      workspace_required =
        "set -- " <>
          shell_escape(dir) <> ~S(/minga_fmt_*; test "$#" -eq 1 && test -d "$1" || exit 99; )

      assert {:ok, %Result{}} =
               Formatter.format(
                 "original\n",
                 workspace_required <> fixture_command("stdout-first", "success"),
                 tmp_dir: dir
               )

      assert File.ls!(dir) == []

      assert {:error, %Failure{exit_code: 7}} =
               Formatter.format(
                 "original\n",
                 workspace_required <> fixture_command("stderr-first", "failure"),
                 tmp_dir: dir
               )

      assert File.ls!(dir) == []
    end

    test "removes its temporary workspace when the caller is brutally canceled", %{tmp_dir: dir} do
      owner = self()

      run_shell = fn _command, _opts ->
        send(owner, {:formatting, self()})

        receive do
          :finish_formatting -> {"", 0}
        end
      end

      caller =
        spawn(fn ->
          receive do
            :format -> Formatter.format("original\n", "cat", tmp_dir: dir, run_shell: run_shell)
          end
        end)

      on_exit(fn -> Process.exit(caller, :kill) end)
      :erlang.trace(caller, true, [:procs])
      send(caller, :format)

      assert_receive {:trace, ^caller, :spawn, cleanup_owner, _initial_call}
      assert_receive {:formatting, ^caller}
      assert [workspace] = File.ls!(dir)
      assert File.read!(Path.join([dir, workspace, "input"])) == "original\n"

      owner_monitor = Process.monitor(cleanup_owner)
      Process.exit(caller, :kill)

      assert_receive {:DOWN, ^owner_monitor, :process, ^cleanup_owner, :normal}
      assert File.ls!(dir) == []
    end
  end

  @spec fixture_command(String.t(), String.t()) :: String.t()
  defp fixture_command(order, outcome) do
    "/bin/sh " <> Enum.map_join([@fixture, order, outcome], " ", &shell_escape/1)
  end

  @spec shell_escape(String.t()) :: String.t()
  defp shell_escape(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"
end
