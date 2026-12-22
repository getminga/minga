# Sourced by the worktree launcher and standalone release launcher.
# mcp runs minga-mcp directly; CLI commands start no frontend; interactive launches require a graphical display and GTK4 on Linux.
launch_purpose() {
  first_command=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --help|-h|--version|-v|--headless) printf '%s\n' cli; return ;;
      --config|--debug-log|-D|--name|--sname|--cookie-file|--host|--port|--mcp-server)
        [ "$#" -ge 2 ] || break
        shift 2
        continue ;;
      --mcp-server=*) ;;
      --) break ;;
      -*) ;;
      *)
        if [ -z "$first_command" ]; then
          first_command=$1
          if [ "$first_command" = mcp ]; then
            printf '%s\n' mcp
            return
          fi
        fi ;;
    esac
    shift
  done
  case "$first_command" in
    mcp) printf '%s\n' mcp ;;
    sessions|detach|kill-session|login|remote) printf '%s\n' cli ;;
    attach) printf '%s\n' attach ;;
    *) printf '%s\n' editor ;;
  esac
}

linux_frontend() {
  renderer=$1 install_hint=$2
  if [ -z "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]; then
    printf 'minga: requires a Wayland or X11 display (WAYLAND_DISPLAY or DISPLAY), or pass --headless.\n' >&2
    return 1
  fi
  if [ ! -x "$renderer" ]; then
    printf 'minga: GTK4 renderer not installed. %s\n' "$install_hint" >&2
    return 1
  fi
  printf '%s\n' gtk
}
