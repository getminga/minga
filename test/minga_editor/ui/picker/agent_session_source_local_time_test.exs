defmodule MingaEditor.UI.Picker.AgentSessionSourceLocalTimeTest do
  use ExUnit.Case, async: true

  alias MingaAgent.RemoteAPI.SessionInfo
  alias MingaAgent.SessionMetadata
  alias MingaEditor.UI.Picker.AgentSessionSource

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
        SessionInfo.new("session-9", self(), "token", metadata),
        -7 * 3600
      )

    assert item.description == "openai/gpt-real · 4 msgs · Sep 13 20:30"
  end

  test "a session without a recorded creation time omits the date" do
    metadata = %SessionMetadata{
      id: "old-session",
      model_name: "gpt-real",
      provider_name: "openai",
      created_at: nil,
      last_message_at: ~U[2026-09-14 03:30:00Z],
      message_count: 4
    }

    item =
      AgentSessionSource.remote_session_item(
        "build-host",
        SessionInfo.new("old-session", self(), "token", metadata),
        -7 * 3600
      )

    assert item.description == "openai/gpt-real · 4 msgs"
  end
end
