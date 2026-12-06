defmodule Minga.LogMessagesRoutingTest do
  # async: false because Logger.configure/1 mutates global state.
  use ExUnit.Case, async: false

  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias Minga.Log

  setup do
    {:ok, _opts} = Options.start_link(name: :"opts_#{System.unique_integer()}")

    if Process.whereis(Minga.EventBus) == nil do
      start_supervised!(Minga.Events.child_spec(name: Minga.EventBus))
    end

    on_exit(fn -> Options.reset() end)

    :ok
  end

  describe "Messages routing" do
    test "broadcasts :log_message when the OTP Logger level would suppress the entry" do
      Options.set(:log_level, :info)
      Options.set(:log_level_editor, :default)

      Events.subscribe(:log_message)

      previous_level = Logger.level()
      Logger.configure(level: :warning)

      on_exit(fn ->
        Logger.configure(level: previous_level)
        Events.unsubscribe(:log_message)
      end)

      Minga.Log.info(:editor, "Grammar org registered successfully")

      assert_receive {:minga_event, :log_message, %LogMessageEvent{text: text, level: :info}},
                     500

      assert text =~ "Grammar org registered successfully"
      assert text =~ "[editor/info]"
    end

    test "Minga.Log.error preserves error severity when Logger suppresses it" do
      Options.set(:log_level, :info)
      Options.set(:log_level_editor, :default)

      Events.subscribe(:log_message)

      previous_level = Logger.level()
      Logger.configure(level: :none)

      on_exit(fn ->
        Logger.configure(level: previous_level)
        Events.unsubscribe(:log_message)
      end)

      Minga.Log.error(:editor, "startup aborted")

      assert_receive {:minga_event, :log_message, %LogMessageEvent{text: text, level: :error}},
                     500

      assert text =~ "startup aborted"
      assert text =~ "[editor/error]"
    end

    test "OTP fallback preserves the identity of a locally recorded row" do
      Options.set(:log_level, :info)
      Options.set(:log_level_editor, :default)
      Events.subscribe(:log_message)

      previous_level = Logger.level()
      Logger.configure(level: :warning)

      on_exit(fn ->
        Logger.configure(level: previous_level)
        Events.unsubscribe(:log_message)
      end)

      owner = self()
      Minga.Log.info_recorded(:editor, "Opened: a file")

      assert_receive {:minga_event, :log_message,
                      %LogMessageEvent{
                        text: "[editor/info] Opened: a file",
                        level: :info,
                        subsystem: :editor,
                        stored_by: ^owner
                      }}
    end

    test "lifecycle delivery survives a threshold increase at the Logger admission gate" do
      Events.subscribe(:log_message)
      previous_level = Logger.level()
      Logger.configure(level: :info)
      tag = "threshold-change-#{System.unique_integer([:positive])}"

      on_exit(fn ->
        :logger.remove_primary_filter(:minga_test_raise_threshold)
        Logger.configure(level: previous_level)
      end)

      # Logger has admitted the record at the old threshold. Raise the
      # threshold and reject this in-flight record before any handler sees it.
      assert :ok =
               :logger.add_primary_filter(
                 :minga_test_raise_threshold,
                 {&raise_threshold_and_reject/2, {tag, self()}}
               )

      assert :ok = Log.message(:warning, :lsp, tag)
      assert_received {:threshold_raised, ^tag}
      assert Logger.level() == :none

      text = "[lsp/warning] " <> tag

      assert_received {:minga_event, :log_message,
                       %LogMessageEvent{text: ^text, level: :warning, subsystem: :lsp}}

      refute_received {:minga_event, :log_message, %LogMessageEvent{text: ^text}}

      :sys.get_state(Minga.Log.MessagesBuffer)
      archive = Minga.Buffer.content(Log.messages_buffer())
      assert Enum.count(String.split(archive, "\n"), &String.ends_with?(&1, tag)) == 1
    end

    @tag :tmp_dir
    test "file logging retains normal filters and mirrors equal lifecycle events without echoing",
         %{
           tmp_dir: dir
         } do
      Events.subscribe(:log_message)
      previous_level = Logger.level()
      Logger.configure(level: :info)
      Options.set(:log_level_lsp, :warning)
      path = Path.join(dir, "diagnostic.log")

      on_exit(fn ->
        :logger.remove_handler(:minga_test_file)
        Logger.configure(level: previous_level)
      end)

      assert :ok =
               :logger.add_handler(:minga_test_file, :logger_std_h, %{
                 level: :all,
                 config: %{type: {:file, String.to_charlist(path)}},
                 formatter:
                   {:logger_formatter,
                    %{template: [:level, " ", :minga_subsystem, " ", :msg, "\n"]}}
               })

      tag = "file-route-#{System.unique_integer([:positive])}"
      blocked = tag <> " blocked"
      warning = tag <> " ordinary"
      notice = tag <> " notice"
      fallback = tag <> " fallback"

      Log.info(:lsp, blocked)
      Log.warning(:lsp, warning)
      Log.message(:warning, :lsp, notice)
      Log.message(:warning, :lsp, notice)
      Logger.configure(level: :none)
      Log.error(:lsp, fallback)

      warning_text = "[warning] " <> warning
      notice_text = "[lsp/warning] " <> notice
      fallback_text = "[lsp/error] " <> fallback

      assert_received {:minga_event, :log_message,
                       %LogMessageEvent{text: ^warning_text, level: :warning, subsystem: :lsp}}

      for _ <- 1..2 do
        assert_received {:minga_event, :log_message,
                         %LogMessageEvent{text: ^notice_text, level: :warning, subsystem: :lsp}}
      end

      assert_received {:minga_event, :log_message,
                       %LogMessageEvent{text: ^fallback_text, level: :error, subsystem: :lsp}}

      refute_received {:minga_event, :log_message, %LogMessageEvent{subsystem: :lsp}}

      :sys.get_state(Minga.Log.MessagesBuffer)
      lines = Log.messages_buffer() |> Minga.Buffer.content() |> String.split("\n")
      assert Enum.count(lines, &String.ends_with?(&1, notice)) == 2
      assert Enum.count(lines, &String.ends_with?(&1, warning)) == 1
      assert Enum.count(lines, &String.ends_with?(&1, fallback)) == 1
      refute Enum.any?(lines, &String.ends_with?(&1, blocked))

      assert :ok = :logger_std_h.filesync(:minga_test_file)

      assert File.read!(path) |> String.split("\n") |> Enum.filter(&String.contains?(&1, tag)) ==
               [
                 "warning lsp " <> warning,
                 "warning lsp " <> notice,
                 "warning lsp " <> notice
               ]
    end
  end

  defp raise_threshold_and_reject(%{msg: {:string, message}}, {tag, caller}) do
    if IO.iodata_to_binary(message) == tag do
      :ok = :logger.set_primary_config(:level, :none)
      send(caller, {:threshold_raised, tag})
      :stop
    else
      :ignore
    end
  end

  defp raise_threshold_and_reject(_event, _state), do: :ignore
end
