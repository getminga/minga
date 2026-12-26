defmodule MingaEditor.UI.Picker.AgentSessionSourceLocalTimeTest do
  use ExUnit.Case, async: true

  alias MingaAgent.RemoteAPI.SessionInfo
  alias MingaAgent.SessionMetadata
  alias MingaEditor.UI.Picker.AgentSessionSource

  test "a remote session shows its relative age from SwitcherSections.age/2" do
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
        DateTime.to_unix(at, :second) + 7_200
      )

    assert item.description == "openai/gpt-real · 4 msgs · 2 h"
  end

  test "a session without a recorded creation time omits the age" do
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
        DateTime.to_unix(~U[2026-09-14 05:30:00Z], :second)
      )

    assert item.description == "openai/gpt-real · 4 msgs"
  end
end
