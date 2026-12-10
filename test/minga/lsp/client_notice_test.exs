defmodule Minga.LSP.ClientNoticeTest do
  # The real stdio fixture spawns OS processes, and log levels are VM-wide.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Events.LspStatusEvent
  alias Minga.LSP.Client
  alias Minga.RenderModel.UI.OutputDrawer
  alias Minga.Test.Call
  alias Minga.Test.MockLSPServer
  alias MingaEditor.UI.Panel.MessageStore

  @moduletag :heavy
  @moduletag timeout: 60_000

  setup do
    previous_lsp = Minga.Config.get(:log_level_lsp)
    previous_otp = Logger.level()

    on_exit(fn ->
      Options.set(:log_level_lsp, previous_lsp)
      Logger.configure(level: previous_otp)
    end)

    ctx = start_editor("hello", events_registry: Events.default_registry())
    Events.subscribe(:lsp_status_changed)
    %{ctx: ctx}
  end

  for {lsp_level, otp_level} <- [debug: :info, none: :none] do
    test "notices and failures reach archive and drawers once at #{lsp_level}/#{otp_level}", %{
      ctx: ctx
    } do
      Options.set(:log_level_lsp, unquote(lsp_level))
      Logger.configure(level: unquote(otp_level))
      name = :"notice_fixture_#{System.unique_integer([:positive])}"
      config = %{MockLSPServer.server_config() | name: name}
      client = start_client(config)

      assert_receive {:minga_event, :lsp_status_changed,
                      %LspStatusEvent{name: ^name, status: :ready}}

      notices = [
        {"window/logMessage", 3, "same notice", :info, "info"},
        {"window/logMessage", 3, "same notice", :info, "info"},
        {"window/logMessage", 4, "server trace", :info, "log"},
        {"window/showMessage", 2, "server warning", :warning, "warning"},
        {"window/showMessage", 1, "server error", :error, "error"},
        {"window/showMessageRequest", 2, "server question", :warning, "warning"}
      ]

      params = %{
        "notices" =>
          for {method, type, text, _level, _severity} <- notices do
            %{"method" => method, "params" => %{"type" => type, "message" => text}}
          end
      }

      assert {:ok, nil} = Client.request_sync(client, "mock/notices", params, wait_timeout())

      expected =
        for {_, _, text, level, severity} <- notices,
            do: {level, "[LSP/#{severity}] #{name}: #{text}"}

      assert {:error, {:client_exited, {:server_exited, 17}}} =
               Client.request_sync(client, "mock/exit", %{}, wait_timeout())

      assert_receive {:minga_event, :lsp_status_changed,
                      %LspStatusEvent{name: ^name, status: :crashed}}

      expected =
        List.insert_at(expected, -1, {:warning, "LSP server #{name} exited with code 17"})

      reject_name = :"reject_#{name}"

      start_client(%{
        config
        | name: reject_name,
          args: List.insert_at(config.args, -1, "--reject-initialize")
      })

      assert_receive {:minga_event, :lsp_status_changed,
                      %LspStatusEvent{name: ^reject_name, status: :crashed}}

      rejection =
        ~s(LSP #{reject_name} initialization failed: %{"code" => -32603, "message" => "Initialization rejected"})

      expected = List.insert_at(expected, -1, {:error, rejection})

      command = "missing_#{name}"

      assert {:error, _} =
               start_supervised(
                 {Client,
                  server_config: %{config | command: command}, root_path: System.tmp_dir!()}
               )

      expected =
        List.insert_at(
          expected,
          -1,
          {:warning, "#{name}: #{command} not found on PATH. #{Minga.SearchPath.looked_in()}"}
        )

      assert_archive(expected)
      send_keys_sync(ctx, "<Space>bm")
      assert %{title: "Messages"} = messages = output_drawer(ctx)
      assert_drawer_rows(messages, expected)

      send_keys_sync(ctx, "q")
      send_keys_sync(ctx, "<Space>bW")
      assert %{title: "Warnings"} = warnings = output_drawer(ctx)

      assert_drawer_rows(
        warnings,
        Enum.reject(expected, fn {level, _} -> level == :info end),
        expected
      )
    end
  end

  defp start_client(config) do
    start_supervised!(
      Supervisor.child_spec({Client, server_config: config, root_path: System.tmp_dir!()},
        id: config.name
      )
    )
  end

  defp assert_archive(expected) do
    Call.state(Minga.Log.MessagesBuffer)
    lines = Minga.Log.messages_buffer() |> Buffer.content() |> String.split("\n")

    for {text, entries} <- Enum.group_by(expected, fn {_level, text} -> text end) do
      assert Enum.count(lines, &String.ends_with?(&1, text)) == length(entries)
    end
  end

  defp assert_drawer_rows(drawer, expected, all \\ nil) do
    texts = MapSet.new(all || expected, fn {_level, text} -> text end)

    rows =
      drawer
      |> OutputDrawer.rows_since(0)
      |> Enum.filter(&MapSet.member?(texts, &1.text))

    assert Enum.map(rows, &{&1.level, &1.subsystem, &1.text}) ==
             Enum.map(expected, fn {level, text} ->
               {MessageStore.level_byte(level), MessageStore.subsystem_byte(:lsp), text}
             end)

    assert length(Enum.uniq_by(rows, & &1.id)) == length(expected)
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
