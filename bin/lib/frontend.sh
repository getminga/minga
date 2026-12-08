# Sourced by the worktree launcher and standalone release launcher.
# Attach needs a terminal renderer; mcp runs minga-mcp directly; other CLI commands start no frontend.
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
  selection=$1 renderer=$2 install_hint=$3
  if [ "$selection" != tui ]; then
    if [ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]; then
      if [ -x "$renderer" ]; then
        printf '%s\n' gtk
        return
      fi
      if [ "$selection" = gui ]; then
        printf 'minga: GTK4 renderer not installed. %s\n' "$install_hint" >&2
        return 1
      fi
    elif [ "$selection" = gui ]; then
      printf 'minga: +gui requires a Wayland or X11 display (WAYLAND_DISPLAY or DISPLAY).\n' >&2
      return 1
    fi
  fi

  if [ -n "${MINGA_TTY:-}" ] || [ -t 0 ] || [ -t 1 ] || [ -t 2 ] || ( : <>/dev/tty ) 2>/dev/null; then
    printf '%s\n' tui
  else
    printf 'minga: no terminal available. Run from a terminal, or use a graphical session with the GTK4 renderer installed. %s\n' "$install_hint" >&2
    return 1
  fi
}
