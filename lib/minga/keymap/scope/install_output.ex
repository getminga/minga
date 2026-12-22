defmodule Minga.Keymap.Scope.InstallOutput do
  @moduledoc """
  Keyboard reading in the focused Show output drawer.

  `j` / `k` and the arrows move the selection through the installer's output, `y` copies the selected line, `r` retries a failed install (the output clears and follows the new run), and `q` or `esc` closes the drawer. `r` does nothing while an install runs or after it finished. The drawer is not a text buffer, so there is no search.
  """

  use Minga.Keymap.Scope.Builder,
    name: :install_output,
    display_name: "Install output",
    modal: true

  alias Minga.Keymap.Bindings
  import Minga.Keymap.Sigil

  @impl true
  @spec keymap(Minga.Keymap.Scope.vim_state(), Minga.Keymap.Scope.context()) :: Bindings.node_t()
  def keymap(state, _context) when state in [:normal, :cua] do
    Bindings.new()
    |> Bindings.bind(~k(j), :install_output_down, "Next line")
    |> Bindings.bind(~k(k), :install_output_up, "Previous line")
    |> Bindings.bind([{57_353, 0}], :install_output_down, "Next line")
    |> Bindings.bind([{0xF701, 0}], :install_output_down, "Next line")
    |> Bindings.bind([{57_352, 0}], :install_output_up, "Previous line")
    |> Bindings.bind([{0xF700, 0}], :install_output_up, "Previous line")
    |> Bindings.bind(~k(y), :install_output_copy, "Copy the line")
    |> Bindings.bind(~k(r), :install_output_retry, "Retry the install")
    |> Bindings.bind(~k(q), :install_output_close, "Close")
    |> Bindings.bind(~k(ESC), :install_output_close, "Close")
  end

  def keymap(_state, _context), do: Bindings.new()

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  @impl true
  @spec help_groups(atom()) :: [Minga.Keymap.Scope.help_group()]
  def help_groups(_focus) do
    [
      {"Install output",
       [
         {"j / k", "Move"},
         {"y", "Copy the line"},
         {"r", "Retry a failed install"},
         {"q / esc", "Close"}
       ]}
    ]
  end
end
