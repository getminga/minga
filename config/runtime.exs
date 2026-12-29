import Config

# Port mode: how the BEAM connects to the GUI frontend.
#
# - "connected" — the GUI process spawned us as a child. Our stdin is one end
#   of a socketpair that carries the protocol in both directions, and
#   Port.Manager opens {fd, 0, 0} instead of spawning a new child process.
#   Stdout and stderr are plain pipes the GUI drains into its log. Set by the
#   Swift app via the MINGA_PORT_MODE env var when launching the embedded BEAM release.
#
# - "spawn" (default) — we're the parent. Port.Manager spawns the GUI
#   binary as a child process via Port.open({:spawn_executable, ...}).
port_mode =
  case System.get_env("MINGA_PORT_MODE") do
    "connected" -> :connected
    _ -> :spawn
  end

config :minga, port_mode: port_mode

# The default Erlang logger handler writes to :standard_io (stdout). In connected mode the Swift app appends every stdout line to this same minga.log itself, so logging to stdout would write each record twice, the second time with the app's prefix. Write to the Minga log file from the very start of boot instead. Headless and `mix` invocations keep stdout/stderr logging.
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
  start_editor? = System.get_env("MINGA_STANDALONE_EDITOR") == "1"

  backend =
    cond do
      not start_editor? -> :headless
      System.get_env("MINGA_LAUNCH_BACKEND") == "gtk" -> :gtk
      true -> MingaEditor.Frontend.Resolve.default_backend()
    end

  config :minga, start_editor: start_editor?, backend: backend
end
