defmodule Minga.Frontend.Adapter.GUI.OnboardingEncoder do
  @moduledoc false

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.Encode
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.Onboarding
  alias Minga.RenderModel.UI.Onboarding.AppearanceSection
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.EditingModelOption
  alias Minga.RenderModel.UI.Onboarding.FontOption
  alias Minga.RenderModel.UI.Onboarding.Header
  alias Minga.RenderModel.UI.Onboarding.KeyHint
  alias Minga.RenderModel.UI.Onboarding.KeysSection
  alias Minga.RenderModel.UI.Onboarding.Nav
  alias Minga.RenderModel.UI.Onboarding.PaletteItem
  alias Minga.RenderModel.UI.Onboarding.PreviewRow
  alias Minga.RenderModel.UI.Onboarding.Step
  alias Minga.RenderModel.UI.Onboarding.ThemeOption
  alias Minga.RenderModel.UI.Onboarding.Token

  @op_gui_onboarding Opcodes.gui_onboarding()

  @spec encode(Onboarding.t() | nil, Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(nil, %Caches{} = caches), do: encode(Onboarding.hidden(), caches)

  def encode(%Onboarding{} = model, %Caches{} = caches) do
    fp = :erlang.phash2(model)

    if fp != caches.last_onboarding_fp do
      {encode_command(model), %{caches | last_onboarding_fp: fp}}
    else
      {nil, caches}
    end
  end

  @spec encode_command(Onboarding.t()) :: binary()
  def encode_command(%Onboarding{visible?: false}) do
    encode_wire(to_wire(Onboarding.hidden()))
  end

  def encode_command(%Onboarding{} = model) do
    encode_wire(to_wire(model))
  end

  @spec encode_wire(map()) :: binary()
  defp encode_wire(wire_map) do
    payload = wire_map |> Encode.encode_gui_onboarding() |> IO.iodata_to_binary()

    :gui_onboarding
    |> Writer.new()
    |> Writer.append(<<@op_gui_onboarding>>)
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @doc "Converts a semantic `Minga.RenderModel.UI.Onboarding` struct to the schema map expected by `Minga.Protocol.Encode.encode_gui_onboarding/1`."
  @spec to_wire(Onboarding.t()) :: map()
  def to_wire(%Onboarding{visible?: false}) do
    %{
      visible: 0,
      step_index: 0,
      steps: [],
      header: %{
        header_subtitle: "",
        config_path_display: "",
        save_error: "",
        status_label: ""
      },
      keys: %{
        editing_model: :vim,
        options: [],
        preview_title: "",
        preview_badge: "",
        preview_rows: [],
        palette_title: "",
        palette_crumb: "",
        palette_items: []
      },
      appearance: %{
        theme: "",
        theme_options: [],
        font_family: "",
        font_options: [],
        custom_font_selected: 0,
        custom_font_text: "",
        custom_font_focused: 0,
        custom_font_status: :empty,
        custom_font_status_text: "",
        font_size: 0,
        font_ligatures: 0,
        font_zoom_hint: "",
        ligature_sample: "",
        sample_lines: []
      },
      config_preview_lines: [],
      nav: %{
        can_back: 0,
        can_next: 0,
        next_label: "",
        next_key: "",
        back_label: "",
        back_key: "",
        skip_label: "",
        skip_key: "",
        footer_move_key: "",
        footer_move_label: "",
        footer_next_key: "",
        footer_next_label: ""
      },
      ai: inactive_ai(),
      finish: inactive_finish()
    }
  end

  def to_wire(%Onboarding{} = model) do
    %{
      visible: 1,
      step_index: model.step_index,
      steps: Enum.map(model.steps, &encode_step/1),
      header: encode_header(model.header),
      keys: encode_keys(model.keys),
      appearance: encode_appearance(model.appearance),
      config_preview_lines: Enum.map(model.config_preview_lines, &encode_preview_line/1),
      nav: encode_nav(model.nav),
      ai: inactive_ai(),
      finish: inactive_finish()
    }
  end

  @spec encode_step(Step.t()) :: map()
  defp encode_step(%Step{} = step) do
    %{
      id: step.id,
      label: step.label,
      subtitle: step.subtitle,
      completed: bool_byte(step.completed?)
    }
  end

  @spec encode_header(Header.t()) :: map()
  defp encode_header(%Header{} = header) do
    %{
      header_subtitle: header.header_subtitle,
      config_path_display: header.config_path_display,
      save_error: header.save_error,
      status_label: header.status_label
    }
  end

  @spec encode_keys(KeysSection.t()) :: map()
  defp encode_keys(%KeysSection{} = keys) do
    %{
      editing_model: keys.editing_model,
      options: Enum.map(keys.options, &encode_editing_model_option/1),
      preview_title: keys.preview_title,
      preview_badge: keys.preview_badge,
      preview_rows: Enum.map(keys.preview_rows, &encode_preview_row/1),
      palette_title: keys.palette_title,
      palette_crumb: keys.palette_crumb,
      palette_items: Enum.map(keys.palette_items, &encode_palette_item/1)
    }
  end

  @spec encode_editing_model_option(EditingModelOption.t()) :: map()
  defp encode_editing_model_option(%EditingModelOption{} = opt) do
    %{
      id: opt.id,
      title: opt.title,
      badge: opt.badge,
      description: opt.description,
      selected: bool_byte(opt.selected?),
      hints: Enum.map(opt.hints, &encode_key_hint/1)
    }
  end

  @spec encode_key_hint(KeyHint.t()) :: map()
  defp encode_key_hint(%KeyHint{} = hint) do
    %{key: hint.key, label: hint.label, tone: hint.tone}
  end

  @spec encode_preview_row(PreviewRow.t()) :: map()
  defp encode_preview_row(%PreviewRow{} = row) do
    %{description: row.description, key: row.key}
  end

  @spec encode_palette_item(PaletteItem.t()) :: map()
  defp encode_palette_item(%PaletteItem{} = item) do
    %{label: item.label, key: item.key, muted: bool_byte(item.muted?)}
  end

  @spec encode_appearance(AppearanceSection.t()) :: map()
  defp encode_appearance(%AppearanceSection{} = app) do
    %{
      theme: app.theme,
      theme_options: Enum.map(app.theme_options, &encode_theme_option/1),
      font_family: app.font_family,
      font_options: Enum.map(app.font_options, &encode_font_option/1),
      custom_font_selected: bool_byte(app.custom_font_selected?),
      custom_font_text: app.custom_font_text,
      custom_font_focused: bool_byte(app.custom_font_focused?),
      custom_font_status: app.custom_font_status,
      custom_font_status_text: app.custom_font_status_text,
      font_size: app.font_size,
      font_ligatures: bool_byte(app.font_ligatures?),
      font_zoom_hint: app.font_zoom_hint,
      ligature_sample: app.ligature_sample,
      sample_lines: Enum.map(app.sample_lines, &encode_preview_line/1)
    }
  end

  @spec encode_theme_option(ThemeOption.t()) :: map()
  defp encode_theme_option(%ThemeOption{} = opt) do
    %{
      id: opt.id,
      label: opt.label,
      description: opt.description,
      selected: bool_byte(opt.selected?)
    }
  end

  @spec encode_font_option(FontOption.t()) :: map()
  defp encode_font_option(%FontOption{} = opt) do
    %{
      name: opt.name,
      bundled: bool_byte(opt.bundled?),
      installed: bool_byte(opt.installed?),
      selected: bool_byte(opt.selected?)
    }
  end

  @spec encode_preview_line(ConfigPreviewLine.t()) :: map()
  defp encode_preview_line(%ConfigPreviewLine{} = line) do
    %{
      line_number: line.line_number,
      is_active_step: bool_byte(line.is_active_step?),
      twist_kind: line.twist_kind,
      tokens: Enum.map(line.tokens, &encode_token/1)
    }
  end

  @spec encode_token(Token.t()) :: map()
  defp encode_token(%Token{} = token) do
    %{text: token.text, tone: token.tone}
  end

  @spec encode_nav(Nav.t()) :: map()
  defp encode_nav(%Nav{} = nav) do
    %{
      can_back: bool_byte(nav.can_back?),
      can_next: bool_byte(nav.can_next?),
      next_label: nav.next_label,
      next_key: nav.next_key,
      back_label: nav.back_label,
      back_key: nav.back_key,
      skip_label: nav.skip_label,
      skip_key: nav.skip_key,
      footer_move_key: nav.footer_move_key,
      footer_move_label: nav.footer_move_label,
      footer_next_key: nav.footer_next_key,
      footer_next_label: nav.footer_next_label
    }
  end

  @spec inactive_ai() :: map()
  defp inactive_ai do
    %{
      plugins: [],
      apple_intelligence: %{
        visible: 0,
        status: :checking,
        reason: "",
        selected: 0,
        can_toggle: 0,
        source_label: "",
        label: ""
      },
      oauth: %{
        status: :idle,
        error: "",
        status_label: "",
        action_label: ""
      },
      api_key_providers: [],
      saved_api_keys: [],
      gateway: %{
        expanded: 0,
        has_existing: 0,
        existing_guidance: "",
        name: "",
        base_url: "",
        has_token: 0,
        verify_status: :idle,
        verify_error: "",
        validation_error: "",
        discovered_models: [],
        manual_models: [],
        can_verify: 0,
        has_draft: 0
      },
      credentials_note: "",
      config_preview_footnote: ""
    }
  end

  @spec inactive_finish() :: map()
  defp inactive_finish do
    %{
      phase: :idle,
      apply_outcome: :pending,
      status_text: "",
      recovery_text: "",
      restart_summary: "",
      can_retry: 0,
      can_open_home: 0,
      can_continue_to_home: 0
    }
  end

  @spec bool_byte(boolean()) :: 0 | 1
  defp bool_byte(true), do: 1
  defp bool_byte(false), do: 0
end
