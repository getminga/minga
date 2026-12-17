defmodule Minga.RenderModel.UI.ConfigState do
  @moduledoc false

  # Native settings panel state. The builder projects the editor's config and
  # keymap into plain wire-ready data so the Layer 1 encoder stays free of any
  # MingaEditor dependency:
  #
  #   * `options` is an ordered list of `{name_string, value}` pairs, where value
  #     is a boolean, integer, float, atom, or string. The encoder tags each by
  #     type on the wire.
  #   * `theme_previews` is a list of swatch maps (name, atom, editor_bg,
  #     editor_fg, accent).
  #   * `keybindings` is a list of read-only binding maps (mode, key, command,
  #     description).
  @type value :: boolean() | integer() | float() | atom() | String.t()

  @type option :: {name :: String.t(), value :: value()}

  @type theme_preview :: %{
          name: String.t(),
          atom: String.t(),
          editor_bg: non_neg_integer(),
          editor_fg: non_neg_integer(),
          accent: non_neg_integer()
        }

  @type keybinding :: %{
          mode: String.t(),
          key: String.t(),
          command: String.t(),
          description: String.t()
        }

  # `leader_menu` is the leader keymap as the macOS menu bar mirrors it (gui_menu_bar): every group and
  # command under SPC in which-key order, each with its formatted path after SPC (`"a q f"`), label, section,
  # the command a click runs (empty for a group or a command with arguments) and its ⌘ equivalent.
  @type menu_item :: %{
          path: String.t(),
          label: String.t(),
          section: String.t(),
          kind: :command | :group,
          command: String.t(),
          platform_key: String.t()
        }

  # The snapshot is rebuilt only at connect and on config or keymap changes, but every frame carries it to the
  # encoders, which send it only when it changed. `settings_fingerprint` and `menu_fingerprint` are taken once, when
  # the snapshot is built (`fingerprint/1`), so a frame that changes nothing does not hash every option, binding and
  # menu item again. They are nil on a snapshot built field by field, and the encoders then hash it themselves.
  @type t :: %__MODULE__{
          options: [option()],
          theme_previews: [theme_preview()],
          keybindings: [keybinding()],
          leader_menu: [menu_item()],
          settings_fingerprint: integer() | nil,
          menu_fingerprint: integer() | nil
        }

  @enforce_keys [:options]
  defstruct options: [],
            theme_previews: [],
            keybindings: [],
            leader_menu: [],
            settings_fingerprint: nil,
            menu_fingerprint: nil

  @doc "Records the fingerprints of the settings and the menu, for a snapshot whose contents are final."
  @spec fingerprint(t()) :: t()
  def fingerprint(%__MODULE__{} = state) do
    %{
      state
      | settings_fingerprint: settings_fingerprint(%{state | settings_fingerprint: nil}),
        menu_fingerprint: menu_fingerprint(%{state | menu_fingerprint: nil})
    }
  end

  @doc "The fingerprint of what `gui_config_state` carries: the options, theme previews and keybindings."
  @spec settings_fingerprint(t()) :: integer()
  def settings_fingerprint(%__MODULE__{settings_fingerprint: fingerprint})
      when is_integer(fingerprint),
      do: fingerprint

  def settings_fingerprint(%__MODULE__{} = state),
    do: :erlang.phash2({state.options, state.theme_previews, state.keybindings})

  @doc "The fingerprint of what `gui_menu_bar` carries: the leader menu."
  @spec menu_fingerprint(t()) :: integer()
  def menu_fingerprint(%__MODULE__{menu_fingerprint: fingerprint}) when is_integer(fingerprint),
    do: fingerprint

  def menu_fingerprint(%__MODULE__{leader_menu: items}), do: :erlang.phash2(items)
end
