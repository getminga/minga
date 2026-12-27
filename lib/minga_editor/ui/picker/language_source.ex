defmodule MingaEditor.UI.Picker.LanguageSource do
  @moduledoc """
  Picker source for changing the active buffer's language (major mode).

  Lists all registered languages from the Language registry with icons,
  extensions, and the current language highlighted. Selecting a language
  changes the buffer's filetype, re-seeds per-filetype options, and
  triggers a tree-sitter reparse.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias MingaEditor.Commands.BufferManagement
  alias Minga.Language
  alias Minga.Language.Devicon
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status

  @impl true
  @spec title() :: String.t()
  def title, do: "Set language"

  @impl true
  @spec row_layout() :: MingaEditor.UI.Picker.Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :proportional

  @impl true
  @spec placeholder() :: String.t()
  def placeholder, do: "Filter languages…"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "set"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(ctx) do
    current_ft = current_filetype(ctx)

    Language.all()
    |> Enum.map(fn %Language{} = lang -> format_candidate(lang, current_ft) end)
    |> Enum.sort_by(& &1.label)
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: filetype}, state) when is_atom(filetype) do
    BufferManagement.apply_filetype_change(state, filetype)
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec format_candidate(Language.t(), atom()) :: Item.t()
  defp format_candidate(%Language{} = lang, current_ft) do
    {icon, color} = Devicon.icon_and_color(lang.name)
    exts = format_extensions(lang.extensions)
    active? = lang.name == current_ft

    %Item{
      id: lang.name,
      label: "#{icon} #{lang.label}",
      description: exts,
      icon_color: color,
      active: active?,
      status: if(active?, do: Status.new(:neutral, "current"), else: nil)
    }
  end

  @spec format_extensions([String.t()]) :: String.t()
  defp format_extensions([]), do: ""

  defp format_extensions(exts) do
    exts
    |> Enum.take(4)
    |> Enum.map_join(", ", &".#{&1}")
  end

  @spec current_filetype(Context.t()) :: atom()
  defp current_filetype(%Context{buffers: %{active: buf}}) when is_pid(buf) do
    Buffer.filetype(buf)
  catch
    :exit, _ -> :text
  end

  defp current_filetype(_ctx), do: :text
end
