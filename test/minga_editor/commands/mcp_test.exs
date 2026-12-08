defmodule MingaEditor.Commands.MCPTest do
  @moduledoc false
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Command.Registry
  alias Minga.Config.Options
  alias MingaEditor.Commands.MCP, as: MCPCommands
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effects.McpSetup, as: McpSetupEffect
  alias MingaEditor.PickerUI
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Sources.McpSetup, as: McpSetupSource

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

  describe "McpSetup picker source" do
    test "async_fetch/1 builds detected/other items and surfaces :mcp_server == :off note" do
      fake_exe = write_fake_minga_mcp!()
      ctx = start_editor("hello")

      runner = fn ^fake_exe, ["setup", "--json"] ->
        json =
          JSON.encode!(%{
            "ok" => true,
            "applied" => false,
            "scope" => "user",
            "project_dir" => "/tmp/proj",
            "minga_bin" => "/Applications/Minga.app/Contents/Resources/bin/minga",
            "config" => %{
              "path" => "/tmp/.config/minga/config.exs",
              "exists" => false,
              "mcp_server" => "off",
              "configured" => false,
              "enabled" => false,
              "source" => "default"
            },
            "harnesses" => [
              %{
                "id" => "claude",
                "name" => "Claude Code",
                "kind" => "cli",
                "detected" => true,
                "cli_available" => true,
                "selected_scope" => "user",
                "target" => "/tmp/.claude.json",
                "command" =>
                  "claude mcp add --scope user minga -- /Applications/Minga.app/Contents/Resources/bin/minga mcp",
                "registered" => false
              },
              %{
                "id" => "omp",
                "name" => "omp",
                "kind" => "json",
                "detected" => true,
                "cli_available" => true,
                "selected_scope" => "user",
                "target" => "/tmp/.omp/agent/mcp.json",
                "registered" => false
              },
              %{
                "id" => "cursor",
                "name" => "Cursor",
                "kind" => "json",
                "detected" => false,
                "cli_available" => false,
                "selected_scope" => "user",
                "target" => "/tmp/.cursor/mcp.json",
                "registered" => true
              }
            ]
          })

        {json, 0}
      end

      editor_state = :sys.get_state(ctx.editor)

      picker_context =
        Context.from_editor_state(editor_state, %{
          executable: fake_exe,
          runner: runner
        })

      assert {:ok, items, meta} = McpSetupSource.async_fetch(picker_context)
      assert meta.status =~ ":mcp_server is currently :off"

      assert [connect_all, claude_item, omp_item, cursor_item] = items
      assert {:apply_all, ["claude", "omp"], _, ^fake_exe, _} = connect_all.id
      assert connect_all.label =~ "Connect all detected tools"

      assert claude_item.label == "Claude Code (user)"
      assert claude_item.group == "Detected"
      assert claude_item.status.text == "detected"

      assert omp_item.label == "omp (user)"
      assert omp_item.group == "Detected"

      assert cursor_item.label == "Cursor (user)"
      assert cursor_item.group == "Other"
      assert cursor_item.active == true
      assert cursor_item.status.text == "connected"
    end

    test "async_fetch/1 returns an error when minga-mcp fails" do
      fake_exe = write_fake_minga_mcp!()
      ctx = start_editor("hello")
      editor_state = :sys.get_state(ctx.editor)

      runner = fn ^fake_exe, _args -> {"broken binary", 1} end

      picker_context =
        Context.from_editor_state(editor_state, %{
          executable: fake_exe,
          runner: runner
        })

      assert {:error, msg} = McpSetupSource.async_fetch(picker_context)
      assert msg =~ "broken binary"
    end
  end

  describe "McpSetup effect and :mcp-setup command" do
    test ":mcp-setup opens the McpSetup picker asynchronously without blocking" do
      ctx = start_editor("hello")
      state = :sys.get_state(ctx.editor)

      next_state = MCPCommands.execute(state, :mcp_setup)

      assert {:picker, %{picker_ui: %{source: McpSetupSource}}} =
               next_state.shell_runtime.state.modal
    end

    test "apply_setup_outcome/2 publishes result and includes :mcp_server == :off notice when disabled" do
      options = start_supervised!({Options, name: nil})
      ctx = start_editor("hello", options_server: options)
      state = :sys.get_state(ctx.editor)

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

    test "on_select/2 schedules apply effect through EffectScheduler and applies outcome" do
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
                    "/tmp/proj"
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

      item = %Item{
        id: {:apply, "omp", "user", "/tmp/proj", fake_exe, runner},
        label: "omp (user)"
      }

      state = :sys.get_state(ctx.editor)
      scheduled_state = McpSetupSource.on_select(item, state)
      assert scheduled_state.shell_runtime.state.notice.message =~ "Connecting omp (user)"

      # Also verify McpSetupEffect.run/1 + apply/2 directly.
      request =
        McpSetupEffect.apply_request(["omp"],
          scope: "user",
          project_dir: "/tmp/proj",
          executable: fake_exe,
          runner: runner
        )

      assert {:ok, decoded} = McpSetupEffect.run(request.effect)
      outcome = %Outcome{request: request, value: {:completed, decoded}}
      {applied_state, ^outcome} = McpSetupEffect.apply(state, outcome)
      assert applied_state.shell_runtime.state.notice.message =~ "Connected MCP: omp"
      assert applied_state.shell_runtime.state.notice.message =~ ":mcp_server is :off"
    end

    test "run_doctor/2 schedules doctor effect and displays output in *Help* buffer" do
      fake_exe = write_fake_minga_mcp!()
      ctx = start_editor("hello")
      state = :sys.get_state(ctx.editor)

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

    test "PickerUI.open/3 with McpSetup opens without crashing even when scheduler is nil" do
      ctx = start_editor("hello")
      state = %{:sys.get_state(ctx.editor) | effect_scheduler: nil}
      opened = PickerUI.open(state, McpSetupSource)
      assert {:picker, %{picker_ui: %{source: McpSetupSource}}} = opened.shell_runtime.state.modal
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
