import Config

# Port mode: how the BEAM connects to the GUI frontend.
#
# - "connected" — the GUI process spawned us as a child. Our stdin/stdout
#   are already piped to the GUI. Port.Manager opens {fd, 0, 1} instead
#   of spawning a new child process. Set by the Swift app via the
#   MINGA_PORT_MODE env var when launching the embedded BEAM release.
#
# - "spawn" (default) — we're the parent. Port.Manager spawns the GUI
#   binary as a child process via Port.open({:spawn_executable, ...}).
port_mode =
  case System.get_env("MINGA_PORT_MODE") do
    "connected" -> :connected
    _ -> :spawn
  end

config :minga, port_mode: port_mode

# The default Erlang logger handler writes to :standard_io (stdout). In connected
# mode stdout is the {:packet, 4} binary protocol pipe to the Swift GUI, so
# unframed log text corrupts the stream. Redirect to the Minga log file from
# the very start of boot. Headless and `mix` invocations keep stdout/stderr logging.
if port_mode == :connected do
  log_dir = Minga.UserPaths.data_dir()
  File.mkdir_p!(log_dir)
  log_path = Path.join(log_dir, "minga.log")
  config :logger, :default_handler, config: [type: {:file, String.to_charlist(log_path)}]
end

# Connected mode means the GUI app spawned us. Start the editor with
# the GUI backend so the supervision tree boots Port.Manager, Editor,
# and the parser. Without this, the BEAM process sits idle and the
# Swift frontend sees only its default (empty) SwiftUI state.
if port_mode == :connected do
  config :minga, start_editor: true, backend: :gui
end

standalone_release? = System.get_env("MINGA_STANDALONE_RELEASE") == "1"

if standalone_release? do
  standalone_gui? = System.get_env("MINGA_LAUNCH_BACKEND") == "gtk"

  config :minga,
    start_editor: System.get_env("MINGA_STANDALONE_EDITOR") == "1",
    backend: if(standalone_gui?, do: :gtk, else: :headless)
end
