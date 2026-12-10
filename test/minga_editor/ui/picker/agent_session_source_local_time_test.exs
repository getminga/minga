defmodule MingaEditor.UI.Picker.AgentSessionSourceLocalTimeTest do
  # Changes the application-wide message zone, so it cannot run beside other tests.
  use ExUnit.Case, async: false

  alias MingaAgent.RemoteAPI.SessionInfo
  alias MingaAgent.SessionMetadata
  alias MingaEditor.UI.Picker.AgentSessionSource

  setup do
    previous = Application.get_env(:minga, :message_utc_offset)
    Application.put_env(:minga, :message_utc_offset, -7 * 3600)
    on_exit(fn -> Application.put_env(:minga, :message_utc_offset, previous) end)
  end

  test "a session's time reads in the user's local zone, like its Session started line" do
    at = ~U[2026-09-14 03:30:00Z]

    metadata = %SessionMetadata{
      id: "session-9",
      title: "Fix parser",
      model_name: "gpt-real",
      provider_name: "openai",
      created_at: at,
      last_message_at: at,
      message_count: 4,
      status: :idle
    }

    item =
      AgentSessionSource.remote_session_item(
        "build-host",
        SessionInfo.new("session-9", self(), "token", metadata)
      )

    assert item.description == "openai/gpt-real · 4 msgs · Sep 13 20:30"
  end
end
