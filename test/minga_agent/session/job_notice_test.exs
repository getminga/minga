defmodule MingaAgent.Session.JobNoticeTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Session.JobNotice
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolCall
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart

  @now ~U[2026-11-24 12:00:00Z]

  defp record(id, command, opts \\ []) do
    spec = %{
      command: command,
      cwd: "/tmp",
      background?: true,
      timeout_secs: 30,
      name: Keyword.get(opts, :name),
      tool_call_key: Keyword.get(opts, :tool_call_key)
    }

    Record.admit(id, 1, spec, @now)
  end

  defp reference(bytes \\ 12) do
    {:ok, token} = Reference.token("session", String.duplicate("a", 32))

    %Reference{
      token: token,
      media_type: "text/plain",
      bytes: bytes,
      sha256: String.duplicate("0", 64)
    }
  end

  test "batches every ended job into one host-origin message that is not a user instruction" do
    failed =
      "job-3"
      |> record("make test")
      |> Record.settle(:failed, 42, %{reference: reference(), preview: "PASS"}, @now)

    timed_out = "job-4" |> record("sleep 99") |> Record.settle(:timeout, nil, %{}, @now)
    interrupted = "job-5" |> record("mix phx.server") |> Record.interrupt(:restart, @now)

    assert %Message{
             role: :user,
             content: [%ContentPart{type: :text, text: text}],
             metadata: %{minga_origin: :job_notice, job_ids: ["job-3", "job-4", "job-5"]}
           } = notice = JobNotice.message([failed, timed_out, interrupted])

    assert :ok = JobNotice.validate(notice)
    assert JobNotice.notice?(notice)

    [header, first, second, third] = String.split(text, "\n")
    assert header =~ "Host notice (not from the user)"

    # The agent still receives full structured references and retrieval instructions.
    assert first =~ "Background job job-3 (`make test`) finished: failed, exit 42."
    refute first =~ "PASS"
    assert first =~ ~s|Output reference for fetch_output: {|
    assert first =~ reference().token

    assert second ==
             ~s|Background job job-4 (`sleep 99`) finished: timeout. Use job_output("job-4") to read its output.|

    assert third =~ "Background job job-5 (`mix phx.server`) was interrupted (restart)."
    assert third =~ "not rerun"

    # Visible display text stays compact and never exposes fetch_output JSON, checksums, tokens, or tool instructions.
    display = JobNotice.display_text([failed, timed_out, interrupted])

    assert display ==
             "Tests failed · exit 42\nsleep timed out · output unavailable\nmix phx.server interrupted · output unavailable"

    refute display =~ "fetch_output"
    refute display =~ "job_output"
    refute display =~ reference().token
    refute display =~ reference().sha256
  end

  test "bounds a long command in the agent line and omits the full command from visible summary" do
    long = "mix test " <> String.duplicate("x", 1_000)

    record =
      "job-1" |> record(long) |> Record.settle(:completed, 0, %{reference: reference()}, @now)

    assert [%ReqLLM.Message{content: [%ContentPart{text: agent_text}]}] = [
             JobNotice.message([record])
           ]

    assert agent_text =~ "(`mix test " <> String.duplicate("x", 231) <> "...`)"

    assert JobNotice.display_text([record]) == "Tests passed"
    refute JobNotice.display_text([record]) =~ String.duplicate("x", 20)
  end

  test "uses short bounded command labels to distinguish common non-test/check/build jobs" do
    ref = reference(42)

    git_fetch =
      "job-git"
      |> record("git fetch origin main --prune")
      |> Record.settle(:completed, 0, %{reference: ref}, @now)

    npm_install =
      "job-npm"
      |> record("cd apps/web && NODE_ENV=production npm install lodash --save-dev")
      |> Record.settle(:completed, 0, %{reference: ref}, @now)

    long_cmd = "my_very_long_custom_runner_executable subcommand_name --verbose"

    bounded =
      "job-long"
      |> record(long_cmd)
      |> Record.settle(:failed, 1, %{reference: ref}, @now)

    rg_search =
      "job-rg"
      |> record("rg customer-id lib/")
      |> Record.settle(:completed, 0, %{reference: ref}, @now)

    bun_file =
      "job-bun"
      |> record("bun customer-id.ts")
      |> Record.settle(:completed, 0, %{reference: ref}, @now)

    dotnet_file =
      "job-dotnet"
      |> record("dotnet customer-id.dll")
      |> Record.settle(:completed, 0, %{reference: ref}, @now)

    blank =
      "job-blank"
      |> record("   ")
      |> Record.settle(:completed, 0, %{reference: ref}, @now)

    git_tc = JobNotice.tool_call(git_fetch)
    npm_tc = JobNotice.tool_call(npm_install)
    bounded_tc = JobNotice.tool_call(bounded)
    rg_tc = JobNotice.tool_call(rg_search)
    bun_tc = JobNotice.tool_call(bun_file)
    dotnet_tc = JobNotice.tool_call(dotnet_file)

    assert git_tc.args["summary"] == "git fetch finished"
    assert git_tc.preview.lines == ["$ git fetch origin main --prune"]

    assert npm_tc.args["summary"] == "npm install finished"

    assert npm_tc.preview.lines == [
             "$ cd apps/web && NODE_ENV=production npm install lodash --save-dev"
           ]

    assert rg_tc.args["summary"] == "rg finished"
    refute rg_tc.args["summary"] =~ "customer-id"
    assert rg_tc.preview.lines == ["$ rg customer-id lib/"]

    assert bun_tc.args["summary"] == "bun finished"
    refute bun_tc.args["summary"] =~ "customer-id"
    assert bun_tc.preview.lines == ["$ bun customer-id.ts"]

    assert dotnet_tc.args["summary"] == "dotnet finished"
    refute dotnet_tc.args["summary"] =~ "customer-id"
    assert dotnet_tc.preview.lines == ["$ dotnet customer-id.dll"]

    assert bounded_tc.args["summary"] == "my_very_long_custom_runne... failed · exit 1"
    assert bounded_tc.preview.lines == ["$ #{long_cmd}"]

    assert JobNotice.display_text([git_fetch, npm_install, rg_search, bun_file, dotnet_file]) ==
             "git fetch finished\nnpm install finished\nrg finished\nbun finished\ndotnet finished"

    assert JobNotice.tool_call(blank).args["summary"] == "Command finished"
  end

  test "builds compact tool_call entries for successful, failed, timed out, stopped, and interrupted jobs" do
    ref = reference(42)

    passed =
      "job-1"
      |> record("mix test test/foo_test.exs", tool_call_key: {"req-1", "cp-1", "call-1"})
      |> Record.settle(:completed, 0, %{reference: ref, preview: "10 tests, 0 failures"}, @now)

    passed_tc = JobNotice.tool_call(passed)
    assert passed_tc.id == "job:job-1"
    assert passed_tc.invocation_key == nil
    assert passed_tc.name == "background_job"
    assert passed_tc.status == :complete
    assert passed_tc.is_error == false
    assert passed_tc.collapsed == true
    assert passed_tc.args["summary"] == "Tests passed"
    assert %Preview{kind: :command, lines: ["$ mix test test/foo_test.exs"]} = passed_tc.preview
    assert %Output{reference: ^ref} = passed_tc.output

    failed =
      "job-2"
      |> record("cd apps/web && FOO=bar pytest -q")
      |> Record.settle(:failed, 1, %{reference: ref, preview: "1 failed"}, @now)

    failed_tc = JobNotice.tool_call(failed)
    assert failed_tc.status == :error
    assert failed_tc.is_error == true
    assert failed_tc.collapsed == false
    assert failed_tc.args["summary"] == "Tests failed · exit 1"

    assert %Preview{kind: :command, lines: ["$ cd apps/web && FOO=bar pytest -q"]} =
             failed_tc.preview

    assert %Output{reference: ^ref} = failed_tc.output

    interrupted =
      "job-3"
      |> record("cargo build --release")
      |> Record.interrupt(:owner_down, @now)

    interrupted_tc = JobNotice.tool_call(interrupted)
    assert interrupted_tc.status == :error
    assert interrupted_tc.collapsed == false
    assert interrupted_tc.args["summary"] == "Build interrupted · output unavailable"
    assert interrupted_tc.output == nil
    assert interrupted_tc.result == "Output unavailable."

    service =
      "job-4"
      |> record("mix phx.server", name: "web")
      |> Record.settle(:cancelled, nil, %{}, @now)

    service_tc = JobNotice.tool_call(service)
    assert service_tc.args["summary"] == "Service web stopped · output unavailable"
    assert service_tc.output == nil
  end

  test "updates an existing shell tool_call row in place without duplicating its ID" do
    ref = reference(25)

    existing = %ToolCall{
      id: "call-42",
      name: "shell",
      args: %{"command" => "mix credo --strict", "background" => true},
      status: :complete,
      collapsed: true,
      result: "Background job job-9 started.",
      invocation_key: {"req-1", "cp-1", "call-42"}
    }

    failed =
      "job-9"
      |> record("mix credo --strict", tool_call_key: {"req-1", "cp-1", "call-42"})
      |> Record.settle(:failed, 2, %{reference: ref, preview: "found 3 issues"}, @now)

    updated = JobNotice.tool_call(failed, existing)
    assert updated.id == "call-42"
    assert updated.invocation_key == {"req-1", "cp-1", "call-42"}
    assert updated.name == "background_job"
    assert updated.status == :error
    assert updated.is_error == true
    assert updated.collapsed == false
    assert updated.args["summary"] == "Checks failed · exit 2"
    assert updated.result == "found 3 issues"
    assert %Output{reference: ^ref} = updated.output
    refute updated.result =~ "fetch_output"
    refute updated.result =~ ref.token
  end

  test "rejects user content, wrong roles and malformed job ids" do
    valid = JobNotice.message(["job-1" |> record("x") |> Record.settle(:completed, 0, %{}, @now)])

    for invalid <- [
          ReqLLM.Context.user("Background job job-1 finished"),
          %{valid | role: :system},
          %{valid | content: []},
          %{valid | metadata: %{minga_origin: :job_notice, job_ids: []}},
          %{valid | metadata: %{minga_origin: :job_notice, job_ids: [""]}},
          %{valid | metadata: %{minga_origin: :job_notice}},
          :not_a_message
        ] do
      assert {:error, :invalid_job_notice} = JobNotice.validate(invalid)
    end

    refute JobNotice.notice?(ReqLLM.Context.user("hello"))
  end
end
