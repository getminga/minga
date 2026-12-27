defmodule MingaEditor.Commands.MCPTest do
  @moduledoc false
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Command.Registry
  alias Minga.Config.Options
  alias Minga.Test.Call
  alias MingaEditor.Commands.MCP, as: MCPCommands
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effects.McpSetup, as: McpSetupEffect
  alias MingaEditor.Shell.Traditional.McpSetupDrawerWorkflow

  describe "command registration" do
    test ":mcp_setup, :mcp_doctor, and :mcp_stop are registered commands" do
      assert {:ok, %{name: :mcp_setup, requires_buffer: false}} =
               Registry.lookup(Registry, :mcp_setup)

      assert {:ok, %{name: :mcp_doctor, requires_buffer: false}} =
               Registry.lookup(Registry, :mcp_doctor)

      assert {:ok, %{name: :mcp_stop, requires_buffer: false}} =
               Registry.lookup(Registry, :mcp_stop)
    end
  end

  describe "McpSetup effect and :mcp-setup command" do
    test ":mcp-setup opens the bottom-docked MCP Setup drawer with keyboard focus" do
      ctx = start_editor("hello")
      state = Call.state(ctx.editor)

      next_state = MCPCommands.execute(state, :mcp_setup)

      assert McpSetupDrawerWorkflow.focused?(next_state)
      assert McpSetupDrawerWorkflow.shown(next_state) != nil
    end

    test "inspect_request/1 runs minga-mcp setup --json and applies rows onto the drawer" do
      fake_exe = write_fake_minga_mcp!()
      ctx = start_editor("hello")

      runner = fn ^fake_exe, ["setup", "--json"] ->
        json =
          JSON.encode!(%{
            "ok" => true,
            "applied" => false,
            "config" => %{"enabled" => false, "mcp_server" => "off"},
            "harnesses" => [
              %{
                "id" => "claude",
                "name" => "Claude Code",
                "kind" => "cli",
                "detected" => true,
                "cli_available" => true,
                "selected_scope" => "user",
                "target" => "~/.claude.json",
                "command" => "claude mcp add --scope user minga -- minga mcp",
                "registered" => false
              },
              %{
                "id" => "cursor",
                "name" => "Cursor",
                "kind" => "json",
                "detected" => false,
                "cli_available" => false,
                "selected_scope" => "user",
                "target" => "~/.cursor/mcp.json",
                "registered" => true
              }
            ]
          })

        {json, 0}
      end

      state =
        ctx.editor
        |> Call.state()
        |> McpSetupDrawerWorkflow.open(inspect?: false, executable: fake_exe, runner: runner)

      request = McpSetupEffect.inspect_request(executable: fake_exe, runner: runner)
      assert {:ok, payload} = McpSetupEffect.run(request.effect)
      outcome = %Outcome{request: request, value: {:completed, payload}}
      {applied_state, ^outcome} = McpSetupEffect.apply(state, outcome)

      drawer = McpSetupDrawerWorkflow.shown(applied_state)
      refute drawer.loading?
      refute drawer.mcp_server_enabled?
      assert Enum.map(drawer.rows, & &1.name) == ["claude", "cursor"]
    end

    test "inspect_request/1 returns an error when minga-mcp fails" do
      fake_exe = write_fake_minga_mcp!()
      runner = fn ^fake_exe, _args -> {"broken binary", 1} end

      request = McpSetupEffect.inspect_request(executable: fake_exe, runner: runner)
      assert {:error, msg} = McpSetupEffect.run(request.effect)
      assert msg =~ "broken binary"
    end

    test "apply_setup_outcome/2 publishes result and includes :mcp_server == :off notice when disabled" do
      options = start_supervised!({Options, name: nil})
      ctx = start_editor("hello", options_server: options)
      state = Call.state(ctx.editor)

      report = %{
        "ok" => true,
        "applied" => true,
        "config" => %{"enabled" => false, "mcp_server" => "off"},
        "harnesses" => [
          %{"id" => "claude", "name" => "Claude Code", "status" => "configured"},
          %{
            "id" => "codex",
            "name" => "Codex",
            "status" => "failed",
            "error" => "codex CLI not found on PATH"
          }
        ]
      }

      next_state = McpSetupEffect.apply_setup_outcome(state, report)
      msg = next_state.shell_runtime.state.notice.message
      assert msg =~ "Connected MCP: Claude Code"
      assert msg =~ "Failed: Codex (codex CLI not found on PATH)"
      assert msg =~ ":mcp_server is :off"
      assert msg =~ "set :mcp_server, :read_only"

      # When :mcp_server is enabled in Options, the :off warning is omitted.
      assert {:ok, :read_only} = Options.set(options, :mcp_server, :read_only)
      next_enabled = McpSetupEffect.apply_setup_outcome(state, report)
      enabled_msg = next_enabled.shell_runtime.state.notice.message
      assert enabled_msg =~ "Connected MCP: Claude Code"
      refute enabled_msg =~ ":mcp_server is :off"
    end

    test "apply_request/2 updates open drawer in place without losing selection or focus" do
      fake_exe = write_fake_minga_mcp!()
      options = start_supervised!({Options, name: nil})
      ctx = start_editor("hello", options_server: options)

      runner = fn ^fake_exe,
                  [
                    "setup",
                    "omp",
                    "--apply",
                    "--json",
                    "--scope",
                    "user",
                    "--project",
                    "proj"
                  ] ->
        {JSON.encode!(%{
           "ok" => true,
           "applied" => true,
           "config" => %{"enabled" => false, "mcp_server" => "off"},
           "harnesses" => [
             %{"id" => "omp", "name" => "omp", "status" => "configured"}
           ]
         }), 0}
      end

      inspect_report = %{
        "config" => %{"enabled" => false},
        "harnesses" => [
          %{
            "id" => "claude",
            "name" => "Claude Code",
            "kind" => "cli",
            "detected" => true,
            "cli_available" => true,
            "selected_scope" => "user",
            "target" => "~/.claude.json",
            "registered" => false
          },
          %{
            "id" => "omp",
            "name" => "omp",
            "kind" => "json",
            "detected" => true,
            "cli_available" => true,
            "selected_scope" => "user",
            "target" => "~/.omp/agent/mcp.json",
            "registered" => false
          }
        ]
      }

      state =
        ctx.editor
        |> Call.state()
        |> McpSetupDrawerWorkflow.open(inspect?: false, executable: fake_exe, runner: runner)
        |> McpSetupDrawerWorkflow.apply_inspect_report(inspect_report)
        |> McpSetupDrawerWorkflow.move(:next)

      assert McpSetupDrawerWorkflow.shown(state).selected == "omp"

      request =
        McpSetupEffect.apply_request(["omp"],
          scope: "user",
          project_dir: "proj",
          executable: fake_exe,
          runner: runner
        )

      assert {:ok, decoded} = McpSetupEffect.run(request.effect)
      outcome = %Outcome{request: request, value: {:completed, decoded}}
      {applied_state, ^outcome} = McpSetupEffect.apply(state, outcome)

      assert applied_state.shell_runtime.state.notice.message =~ "Connected MCP: omp"
      assert applied_state.shell_runtime.state.notice.message =~ ":mcp_server is :off"
      assert McpSetupDrawerWorkflow.focused?(applied_state)
      drawer = McpSetupDrawerWorkflow.shown(applied_state)
      assert drawer.selected == "omp"
      omp_row = Enum.find(drawer.rows, &(&1.name == "omp"))
      assert omp_row.registered?
      assert omp_row.glyph == :done
      assert omp_row.actions == [{"Reconnect", "connect_harness"}]
    end

    test "run_doctor/2 schedules doctor effect and displays output in *Help* buffer" do
      fake_exe = write_fake_minga_mcp!()
      ctx = start_editor("hello")
      state = Call.state(ctx.editor)

      runner = fn ^fake_exe, ["doctor"] ->
        {"Minga MCP Doctor\n\n[ok] config :mcp_server = read_only\n", 0}
      end

      request = McpSetupEffect.doctor_request(executable: fake_exe, runner: runner)
      assert {:ok, doc_text} = McpSetupEffect.run(request.effect)
      outcome = %Outcome{request: request, value: {:completed, doc_text}}
      {applied_state, ^outcome} = McpSetupEffect.apply(state, outcome)

      help_content = Minga.Buffer.content(applied_state.workspace.buffers.active)
      assert help_content =~ "Minga MCP Doctor"
      assert help_content =~ "read_only"
    end

    test "McpSetupDrawerWorkflow.open/2 handles nil effect_scheduler gracefully" do
      ctx = start_editor("hello")
      state = %{Call.state(ctx.editor) | effect_scheduler: nil}

      opened = McpSetupDrawerWorkflow.open(state)
      assert McpSetupDrawerWorkflow.focused?(opened)
      drawer = McpSetupDrawerWorkflow.shown(opened)
      refute drawer.loading?
      assert drawer.error =~ "effect scheduler unavailable"
    end
  end

  defp write_fake_minga_mcp! do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga-mcp-cmd-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    path = Path.join(dir, "minga-mcp")
    File.write!(path, "#!/bin/sh\nexit 0\n")
    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm_rf!(dir) end)
    path
  end
end
