defmodule Minga.Remote.MaintenanceTest do
  use ExUnit.Case, async: true

  import MingaAgent.ArtifactRuntimeCase, only: [start_artifact_runtime: 1]

  alias Minga.Remote.Maintenance
  alias MingaAgent.SessionStore

  @moduletag :tmp_dir

  test "periodic maintenance sweep prunes expired sessions and old releases but keeps live sessions",
       %{
         tmp_dir: dir
       } do
    config_dir = Path.join(dir, "config")
    server_dir = Path.join(dir, "server")
    File.mkdir_p!(SessionStore.sessions_dir(config_dir))

    old_ts = DateTime.utc_now() |> DateTime.add(-40 * 86_400, :second) |> DateTime.to_iso8601()
    new_ts = DateTime.utc_now() |> DateTime.to_iso8601()

    write_session(config_dir, "expired-session", old_ts)
    write_session(config_dir, "recent-session", new_ts)
    write_session(config_dir, "live-session", old_ts)

    for {version, mtime} <- [
          {"0.1.0-dev.1", 1_700_000_001},
          {"0.1.0-dev.2", 1_700_000_002},
          {"0.1.0-dev.3", 1_700_000_003}
        ] do
      path = Path.join(server_dir, version)
      File.mkdir_p!(path)
      File.touch!(path, mtime)
    end

    File.ln_s!("0.1.0-dev.3", Path.join(server_dir, "current"))

    pid =
      start_supervised!(
        {Maintenance,
         name: nil,
         enabled?: true,
         interval_ms: 60_000,
         server_dir: server_dir,
         session_store_dir: config_dir,
         artifact_runtime: start_artifact_runtime(Path.join(dir, "artifacts")),
         active_session_ids_fun: fn -> ["live-session"] end,
         retention_days_fun: fn -> 30 end,
         current_version: "0.1.0-dev.3"}
      )

    send(pid, :sweep)
    assert :ok = Maintenance.await_idle(pid)

    refute File.exists?(Path.join(SessionStore.sessions_dir(config_dir), "expired-session.json"))
    assert File.exists?(Path.join(SessionStore.sessions_dir(config_dir), "recent-session.json"))
    assert File.exists?(Path.join(SessionStore.sessions_dir(config_dir), "live-session.json"))
    refute File.dir?(Path.join(server_dir, "0.1.0-dev.1"))
    assert File.dir?(Path.join(server_dir, "0.1.0-dev.2"))
    assert File.dir?(Path.join(server_dir, "0.1.0-dev.3"))
  end

  defp write_session(config_dir, id, timestamp) do
    data = %{
      id: id,
      timestamp: timestamp,
      last_message_at: timestamp,
      title: "Maintenance test session",
      model_name: "test-model",
      provider_name: "stub",
      messages: [{:system, "Session started", :info}],
      message_ids: [1],
      pinned_ids: MapSet.new(),
      usage: %MingaAgent.TurnUsage{input: 0, output: 0, cache_read: 0, cache_write: 0, cost: 0.0},
      continuation: MingaAgent.Session.Continuation.new(),
      branches: [],
      memory: nil
    }

    assert :ok = SessionStore.save(data, config_dir)
  end
end
