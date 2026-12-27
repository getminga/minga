defmodule MingaEditor.UI.Picker.ThemeSource do
  @moduledoc """
  Picker source for browsing and live-previewing editor themes.

  Lists all built-in themes with a dark/light label. Live preview is
  enabled: navigating the picker temporarily switches the entire UI
  to the highlighted theme. Cancelling restores the original.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status

  alias MingaEditor.UI.Theme

  @impl true
  @spec title() :: String.t()
  def title, do: "Theme"

  @impl true
  @spec row_layout() :: MingaEditor.UI.Picker.Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :proportional

  @impl true
  @spec placeholder() :: String.t()
  def placeholder, do: "Filter themes…"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "apply"

  @impl true
  @spec preview?() :: boolean()
  def preview?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(ctx) do
    current_name = current_theme_name(ctx)

    Theme.available()
    |> Enum.map(fn name ->
      {group, family} = theme_metadata(name)
      active? = name == current_name
      display = display_name(name)

      %Item{
        id: name,
        label: "󰏘 #{display}",
        description: family,
        group: group,
        search_text: String.trim("#{display} #{group} #{family}"),
        active: active?,
        status: if(active?, do: Status.new(:neutral, "current"), else: nil)
      }
    end)
    |> Enum.sort_by(fn %Item{id: name, group: group} ->
      {if(group == "Dark", do: 0, else: 1), name}
    end)
  end

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(%Item{id: name}, %EditorState{} = state) when is_atom(name) do
    put_theme(state, Theme.get!(name))
  end

  @impl true
  @spec on_cancel(EditorState.t()) :: EditorState.t()
  def on_cancel(%EditorState{} = state) do
    case state.shell_runtime.state.modal do
      {:picker, %{picker_ui: %{restore_theme: %Theme{} = theme}}} ->
        put_theme(state, theme)

      _ ->
        state
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec put_theme(EditorState.t(), Theme.t()) :: EditorState.t()
  defp put_theme(%EditorState{} = state, %Theme{} = theme) do
    state
    |> EditorState.apply_theme(theme)
    |> MingaEditor.AgentLifecycle.restyle_transcript()
    |> MingaEditor.Shell.Traditional.TaskReviewWorkflow.restyle()
    |> EditorState.reset_frontend_render_state()
  end

  @spec display_name(atom()) :: String.t()
  defp display_name(name) do
    name
    |> Atom.to_string()
    |> String.split("_")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  @spec current_theme_name(term()) :: atom() | nil
  defp current_theme_name(%Context{theme: %Theme{name: name}}) when is_atom(name), do: name
  defp current_theme_name(_ctx), do: nil

  @spec theme_metadata(atom()) :: {String.t(), String.t()}
  defp theme_metadata(:astrodark), do: {"Dark", "AstroNvim"}
  defp theme_metadata(:catppuccin_frappe), do: {"Dark", "Catppuccin"}
  defp theme_metadata(:catppuccin_latte), do: {"Light", "Catppuccin"}

  defp theme_metadata(name) do
    group =
      case Theme.get(name) do
        {:ok, %Theme{editor: %{bg: bg}}} when is_integer(bg) ->
          if light_color?(bg), do: "Light", else: "Dark"

        _ ->
          "Dark"
      end

    {group, ""}
  end

  @spec light_color?(non_neg_integer()) :: boolean()
  defp light_color?(rgb) do
    r = Bitwise.band(Bitwise.bsr(rgb, 16), 0xFF)
    g = Bitwise.band(Bitwise.bsr(rgb, 8), 0xFF)
    b = Bitwise.band(rgb, 0xFF)
    0.299 * r + 0.587 * g + 0.114 * b >= 140.0
  end
end
