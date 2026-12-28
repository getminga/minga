defmodule Minga.LoggerHandlerTest do
  # async: false because Logger handler tests mutate the global Logger/EventBus routing state and shared ETS buffer.
  use ExUnit.Case, async: false

  alias Minga.Buffer
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias Minga.LoggerHandler
  alias Minga.Test.Call

  @buffer_table :minga_log_buffer

  setup do
    LoggerHandler.ensure_buffer_table()

    if Process.whereis(Minga.EventBus) == nil do
      start_supervised!(Minga.Events.child_spec(name: Minga.EventBus))
    end

    LoggerHandler.clear_buffer()
    :ok
  end

  describe "ensure_buffer_table/0" do
    test "creates the ETS table" do
      assert :ets.whereis(@buffer_table) != :undefined
    end

    test "is idempotent" do
      assert LoggerHandler.ensure_buffer_table() == :ok
      assert LoggerHandler.ensure_buffer_table() == :ok
      assert :ets.whereis(@buffer_table) != :undefined
    end
  end

  test "keeps crash diagnostics but does not log raw process and neighbour mailboxes" do
    tag = "logger-filter-#{System.unique_integer([:positive])}"
    queued = {:file_to_attach, tag <> "-private"}

    :logger.log(:error, %{
      label: {:proc_lib, :crash},
      report: [
        [pid: self(), messages: [queued], error_info: tag],
        [neighbour: [messages: [queued]]]
      ]
    })

    assert_messages_buffer_contains(tag)
    refute Buffer.content(Minga.Log.messages_buffer()) =~ tag <> "-private"
  end

  describe "log/2 routing to the shared *Messages* buffer" do
    test "appends entries to Minga.Log.messages_buffer/0" do
      tag = "logger-handler-shared-#{System.unique_integer([:positive])}"
      event = %{level: :error, msg: {:string, tag}, meta: %{}}

      LoggerHandler.log(event, %{})

      buf = Minga.Log.messages_buffer()
      assert is_pid(buf)
      assert_messages_buffer_contains(tag)
    end

    test "stamps the logger's event time, the second minga.log records" do
      tag = "logger-handler-time-#{System.unique_integer([:positive])}"
      at = ~U[2026-11-30 23:25:07.250000Z]
      time = DateTime.to_unix(at, :microsecond)
      Events.subscribe(:log_message)
      on_exit(fn -> Events.unsubscribe(:log_message) end)

      LoggerHandler.log(%{level: :warning, msg: {:string, tag}, meta: %{time: time}}, %{})

      assert_receive {:minga_event, :log_message, %LogMessageEvent{occurred_at: ^at}}
      assert_messages_buffer_contains("[23:25:07] [warning] " <> tag)
    end

    test "preserves level prefix in the formatted text" do
      tag = "logger-handler-level-#{System.unique_integer([:positive])}"

      LoggerHandler.log(%{level: :warning, msg: {:string, tag}, meta: %{}}, %{})

      assert_messages_buffer_contains("[warning] " <> tag)
    end

    test "formats erlang format strings" do
      tag = "logger-handler-fmt-#{System.unique_integer([:positive])}"

      LoggerHandler.log(
        %{level: :info, msg: {~c"~s pid=~p", [tag, self()]}, meta: %{}},
        %{}
      )

      assert_messages_buffer_contains(tag)
    end

    test "fans out recorded prose without adding the owner to archived text" do
      Events.subscribe(:log_message)
      on_exit(fn -> Events.unsubscribe(:log_message) end)
      owner = self()
      tag = "logger-handler-origin-#{System.unique_integer([:positive])}"

      LoggerHandler.log(
        %{
          level: :info,
          msg: {:string, tag},
          meta: %{minga_stored_by: owner, minga_subsystem: :editor}
        },
        %{}
      )

      assert_receive {:minga_event, :log_message,
                      %LogMessageEvent{text: text, subsystem: :editor, stored_by: ^owner}}

      assert text == "[info] " <> tag
      assert_messages_buffer_contains(text)
    end

    test "reports critical logger events as error severity" do
      Events.subscribe(:log_message)

      on_exit(fn -> Events.unsubscribe(:log_message) end)

      for level <- [:critical, :alert, :emergency] do
        tag = "logger-handler-#{level}-#{System.unique_integer([:positive])}"

        LoggerHandler.log(%{level: level, msg: {:string, tag}, meta: %{}}, %{})

        assert_receive {:minga_event, :log_message, %LogMessageEvent{text: text, level: :error}}

        assert text =~ tag
      end
    end
  end

  describe "flush_buffer/0" do
    test "returns and clears entries that the LoggerHandler queued before any subscribers" do
      LoggerHandler.buffer_entry("test-flush", :info)
      assert :ets.info(@buffer_table, :size) >= 1

      entries = LoggerHandler.flush_buffer()

      assert [%LogMessageEvent{level: :info, occurred_at: %DateTime{}}] =
               Enum.filter(entries, &(&1.text == "test-flush"))

      assert :ets.info(@buffer_table, :size) == 0
    end

    test "keeps each buffered event's own time, level and subsystem, oldest first" do
      first = %LogMessageEvent{
        text: "early-warning",
        level: :warning,
        subsystem: :editor,
        occurred_at: ~U[2026-12-01 08:15:42.123456Z]
      }

      LoggerHandler.buffer_entry("later", :info)
      later = Enum.find(LoggerHandler.flush_buffer(), &(&1.text == "later"))

      :ets.insert(@buffer_table, {System.unique_integer([:monotonic]), first})
      :ets.insert(@buffer_table, {System.unique_integer([:monotonic]), later})

      assert [^first, ^later] =
               Enum.filter(LoggerHandler.flush_buffer(), &(&1.text in ["early-warning", "later"]))
    end

    test "returns empty list when buffer is empty" do
      assert LoggerHandler.flush_buffer() == []
    end
  end

  defp assert_messages_buffer_contains(tag) do
    Call.state(Minga.Log.MessagesBuffer)
    content = Buffer.content(Minga.Log.messages_buffer())

    assert String.contains?(content, tag),
           "expected #{inspect(tag)} in *Messages* buffer; got:\n#{content}"
  end
end
