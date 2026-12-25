defmodule MingaEditor.State.Onboarding do
  @moduledoc """
  BEAM-owned state machine for the `Servus.` onboarding wizard (#6085).

  Registers only `[:keys, :appearance]` in Slice 1 so later slices of #6084 add `:ai`, `:integrations`, and `:extras` without re-versioning the shell protocol. Owns the active step, completion flags, pre-wizard rollback snapshot, text-input focus isolation flag, inline `save_error`, draft options, frontend-reported monospace fonts, `custom_font_status`, and `6..72 pt` font-size clamping.
  """

  alias Minga.Config.OnboardingWriter
  alias Minga.RenderModel.UI.Onboarding.AppearanceSection
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.FontOption
  alias Minga.RenderModel.UI.Onboarding.Token

  @steps [:keys, :appearance]
  @min_font_size 6
  @max_font_size 72
  @bundled_fonts []
  @fallback_font "monospace"
  @bundled_themes [:catppuccin_frappe, :catppuccin_latte, :astrodark]

  @type step_id :: :keys | :appearance
  @type origin :: :first_run | :setup
  @type custom_font_status :: AppearanceSection.custom_font_status()

  @type rollback_snapshot :: %{
          required(:editing_model) => :vim | :cua,
          required(:theme) => atom(),
          required(:font_family) => String.t(),
          required(:font_size) => pos_integer(),
          required(:font_ligatures) => boolean(),
          required(:font_size_override) => pos_integer() | nil,
          optional(:preview_seqs) => %{atom() => pos_integer()}
        }

  @type first_run_facts :: %{
          required(:backend) => atom(),
          required(:gui?) => boolean(),
          required(:startup_file) => String.t() | nil,
          required(:startup_directory) => String.t() | nil,
          required(:config_path) => String.t(),
          required(:gui_settings_path) => String.t(),
          required(:known_projects) => [term()],
          required(:session_dir) => String.t(),
          optional(:storyboard?) => boolean(),
          optional(:driver?) => boolean()
        }

  @type t :: %__MODULE__{
          steps: [step_id()],
          active_step: step_id(),
          completed_steps: MapSet.t(step_id()),
          origin: origin(),
          config_path: String.t(),
          config_path_display: String.t(),
          gui_settings_path: String.t(),
          rollback_snapshot: rollback_snapshot(),
          editing_model: :vim | :cua,
          theme: atom(),
          font_family: String.t(),
          available_fonts: [String.t()],
          fonts_reported?: boolean(),
          custom_font_selected?: boolean(),
          custom_font_text: String.t(),
          custom_font_focused?: boolean(),
          custom_font_status: custom_font_status(),
          font_size: pos_integer(),
          font_ligatures?: boolean(),
          saving?: boolean(),
          save_request_id: reference() | nil,
          save_error: String.t()
        }

  @enforce_keys [:config_path, :gui_settings_path, :rollback_snapshot]
  defstruct steps: @steps,
            active_step: :keys,
            completed_steps: MapSet.new(),
            origin: :setup,
            config_path: "",
            config_path_display: "",
            gui_settings_path: "",
            rollback_snapshot: nil,
            editing_model: :vim,
            theme: :catppuccin_frappe,
            font_family: "Menlo",
            available_fonts: [],
            fonts_reported?: false,
            custom_font_selected?: false,
            custom_font_text: "",
            custom_font_focused?: false,
            custom_font_status: :empty,
            font_size: 13,
            font_ligatures?: true,
            saving?: false,
            save_request_id: nil,
            save_error: ""

  @doc "Returns the ordered list of registered steps in Slice 1."
  @spec steps() :: [step_id()]
  def steps, do: @steps

  @doc "Returns the bundled theme IDs rendered as cards on Step 2."
  @spec bundled_themes() :: [atom()]
  def bundled_themes, do: @bundled_themes

  @doc "Returns the coding font families bundled in the Minga distribution."
  @spec bundled_fonts() :: [String.t()]
  def bundled_fonts, do: @bundled_fonts

  @doc "Returns the minimum allowed onboarding font size in points."
  @spec min_font_size() :: pos_integer()
  def min_font_size, do: @min_font_size

  @doc "Returns the maximum allowed onboarding font size in points."
  @spec max_font_size() :: pos_integer()
  def max_font_size, do: @max_font_size

  @doc "Clamps a font size integer into `6..72` pt."
  @spec clamp_font_size(integer()) :: pos_integer()
  def clamp_font_size(size) when is_integer(size) do
    size |> max(@min_font_size) |> min(@max_font_size)
  end

  @doc """
  Evaluates the strict first-run gating rule.

  First-run onboarding opens ONLY when all four conditions hold:
  1. GUI launch (never `:headless`, never `:tui`, never Storyboard, never driver launch)
  2. No CLI file or directory argument
  3. Neither `config.exs` nor `gui_settings.exs` exists at the paths resolved by `Minga.Config.Loader`
  4. No known projects and no saved sessions exist
  """
  @spec should_auto_open?(first_run_facts()) :: boolean()
  def should_auto_open?(facts) when is_map(facts) do
    gui_launch?(facts) and
      no_cli_targets?(facts) and
      no_existing_config?(facts) and
      no_prior_usage?(facts)
  end

  @doc "Constructs a new onboarding state pre-populated from current options and a rollback snapshot."
  @spec new(keyword()) :: t()
  def new(opts) do
    snapshot = Keyword.fetch!(opts, :rollback_snapshot)
    config_path = Keyword.fetch!(opts, :config_path)
    gui_settings_path = Keyword.fetch!(opts, :gui_settings_path)
    origin = Keyword.get(opts, :origin, :setup)
    available_fonts = normalize_fonts(Keyword.get(opts, :available_fonts, []))
    fonts_reported? = Keyword.get(opts, :fonts_reported?, available_fonts != [])
    clamped_size = clamp_font_size(snapshot.font_size)

    {font_family, custom_selected?, custom_text} =
      reconcile_font_choice(
        origin,
        snapshot.font_family,
        "",
        false,
        available_fonts,
        fonts_reported?
      )

    %__MODULE__{
      steps: @steps,
      active_step: :keys,
      completed_steps: MapSet.new(),
      origin: origin,
      config_path: config_path,
      config_path_display: OnboardingWriter.display_path(config_path),
      gui_settings_path: gui_settings_path,
      rollback_snapshot: snapshot,
      editing_model: snapshot.editing_model,
      theme: snapshot.theme,
      font_family: font_family,
      available_fonts: available_fonts,
      fonts_reported?: fonts_reported?,
      custom_font_selected?: custom_selected?,
      custom_font_text: custom_text,
      custom_font_focused?: false,
      custom_font_status: compute_font_status(custom_text, available_fonts),
      font_size: clamped_size,
      font_ligatures?: snapshot.font_ligatures,
      saving?: false,
      save_request_id: nil,
      save_error: ""
    }
  end

  @doc "Returns the 0-based index of the active step."
  @spec active_step_index(t()) :: non_neg_integer()
  def active_step_index(%__MODULE__{steps: steps, active_step: active}) do
    Enum.find_index(steps, &(&1 == active)) || 0
  end

  @doc "Returns true when the active step is the final registered step."
  @spec final_step?(t()) :: boolean()
  def final_step?(%__MODULE__{steps: steps, active_step: active}) do
    final_step_match?(steps, active)
  end

  @spec final_step_match?([step_id()], step_id()) :: boolean()
  defp final_step_match?([step], step), do: true
  defp final_step_match?([_head | rest], active), do: final_step_match?(rest, active)
  defp final_step_match?([], _active), do: false

  @doc "Returns the effective font family to preview live (falling back to monospace when custom font is empty or not found)."
  @spec effective_font_family(t()) :: String.t()
  def effective_font_family(
        %__MODULE__{custom_font_selected?: true, custom_font_status: :found} = state
      ),
      do: String.trim(state.custom_font_text)

  def effective_font_family(%__MODULE__{custom_font_selected?: true}),
    do: @fallback_font

  def effective_font_family(%__MODULE__{font_family: family}), do: family

  @doc "Returns the font family value to persist to `config.exs`."
  @spec persisted_font_family(t()) :: String.t()
  def persisted_font_family(
        %__MODULE__{custom_font_selected?: true, custom_font_text: text} = state
      ) do
    trimmed = String.trim(text)
    if trimmed == "", do: state.font_family, else: trimmed
  end

  def persisted_font_family(%__MODULE__{font_family: family}), do: family

  @doc "Returns the map of managed options to preview and persist in `config.exs`."
  @spec draft_options(t()) :: OnboardingWriter.options_map()
  def draft_options(%__MODULE__{} = state) do
    %{
      editing_model: state.editing_model,
      theme: state.theme,
      font_family: persisted_font_family(state),
      font_size: state.font_size,
      font_ligatures: state.font_ligatures?
    }
  end

  @doc "Returns true if any text input inside onboarding holds focus."
  @spec text_input_focused?(t()) :: boolean()
  def text_input_focused?(%__MODULE__{custom_font_focused?: focused?}), do: focused?

  @doc "Jumps directly to a registered step (by atom or wire string id) while preserving all drafts."
  @spec select_step(t(), step_id() | String.t()) :: t()
  def select_step(%__MODULE__{} = state, step_id) when is_binary(step_id) do
    case parse_step_id(state.steps, step_id) do
      {:ok, step} -> select_step(state, step)
      :error -> state
    end
  end

  def select_step(%__MODULE__{steps: steps} = state, step) when is_atom(step) do
    if step in steps do
      %{state | active_step: step, custom_font_focused?: false}
    else
      state
    end
  end

  @doc "Advances to the next registered step and marks the current step completed."
  @spec next(t()) :: t()
  def next(%__MODULE__{steps: steps, active_step: active, completed_steps: completed} = state) do
    idx = active_step_index(state)

    case Enum.at(steps, idx + 1) do
      nil ->
        %{state | completed_steps: MapSet.put(completed, active), custom_font_focused?: false}

      next_step ->
        %{
          state
          | active_step: next_step,
            completed_steps: MapSet.put(completed, active),
            custom_font_focused?: false
        }
    end
  end

  @doc "Moves back to the previous registered step if one exists."
  @spec back(t()) :: t()
  def back(%__MODULE__{steps: steps} = state) do
    case active_step_index(state) do
      0 -> state
      idx -> %{state | active_step: Enum.at(steps, idx - 1), custom_font_focused?: false}
    end
  end

  @doc "Sets the draft editing model (`:vim` or `:cua`)."
  @spec set_editing_model(t(), :vim | :cua) :: t()
  def set_editing_model(%__MODULE__{} = state, model) when model in [:vim, :cua] do
    %{state | editing_model: model}
  end

  @doc "Sets the draft theme atom."
  @spec set_theme(t(), atom()) :: t()
  def set_theme(%__MODULE__{} = state, theme) when is_atom(theme) do
    %{state | theme: theme}
  end

  @doc "Selects a font option by name, or enters custom-font mode when `family` is `\"\"`."
  @spec set_font_family(t(), String.t()) :: t()
  def set_font_family(%__MODULE__{} = state, "") do
    text = state.custom_font_text

    %{
      state
      | custom_font_selected?: true,
        custom_font_status: compute_font_status(text, state.available_fonts)
    }
  end

  def set_font_family(%__MODULE__{} = state, family) when is_binary(family) do
    trimmed = String.trim(family)

    if trimmed == "" do
      set_font_family(state, "")
    else
      %{
        state
        | font_family: trimmed,
          custom_font_selected?: false,
          custom_font_focused?: false
      }
    end
  end

  @doc "Updates whether the custom font text input holds focus."
  @spec set_custom_font_focus(t(), boolean()) :: t()
  def set_custom_font_focus(%__MODULE__{} = state, focused?) when is_boolean(focused?) do
    custom_selected? = state.custom_font_selected? or focused?

    %{
      state
      | custom_font_selected?: custom_selected?,
        custom_font_focused?: focused?,
        custom_font_status: compute_font_status(state.custom_font_text, state.available_fonts)
    }
  end

  @doc "Updates the custom font input text and recomputes `custom_font_status`."
  @spec set_custom_font_text(t(), String.t()) :: t()
  def set_custom_font_text(%__MODULE__{} = state, text) when is_binary(text) do
    %{
      state
      | custom_font_selected?: true,
        custom_font_text: text,
        custom_font_status: compute_font_status(text, state.available_fonts)
    }
  end

  @doc "Sets the draft font size clamped to `6..72` pt."
  @spec set_font_size(t(), integer()) :: t()
  def set_font_size(%__MODULE__{} = state, size) when is_integer(size) do
    %{state | font_size: clamp_font_size(size)}
  end

  @doc "Sets the draft font ligatures toggle."
  @spec set_font_ligatures(t(), boolean()) :: t()
  def set_font_ligatures(%__MODULE__{} = state, enabled?) when is_boolean(enabled?) do
    %{state | font_ligatures?: enabled?}
  end

  @doc "Updates the frontend-reported monospace font families and refreshes custom font matching."
  @spec set_available_fonts(t(), String.t() | [String.t()]) :: t()
  def set_available_fonts(%__MODULE__{} = state, families) do
    normalized = normalize_fonts(families)

    {font_family, custom_selected?, custom_text} =
      reconcile_font_choice(
        state.origin,
        state.font_family,
        state.custom_font_text,
        state.custom_font_selected?,
        normalized,
        true
      )

    %{
      state
      | available_fonts: normalized,
        fonts_reported?: true,
        font_family: font_family,
        custom_font_selected?: custom_selected?,
        custom_font_text: custom_text,
        custom_font_status: compute_font_status(custom_text, normalized)
    }
  end

  @doc "Splits a newline-delimited UTF-8 font list, trims whitespace, and removes empty entries."
  @spec normalize_fonts(String.t() | [String.t()]) :: [String.t()]
  def normalize_fonts(raw) when is_binary(raw) do
    raw
    |> String.split("\n")
    |> normalize_fonts()
  end

  def normalize_fonts(families) when is_list(families) do
    families
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(&String.downcase/1)
  end

  @doc "Returns true while an asynchronous Finish save is in progress."
  @spec saving?(t()) :: boolean()
  def saving?(%__MODULE__{saving?: saving?}), do: saving?

  @doc "Marks the wizard as actively saving for `request_id` and clears any stale error."
  @spec begin_save(t(), reference() | nil) :: t()
  def begin_save(%__MODULE__{} = state, request_id \\ nil)
      when is_reference(request_id) or is_nil(request_id) do
    %{state | saving?: true, save_request_id: request_id, save_error: ""}
  end

  @doc "Ends an in-flight save with an inline error message."
  @spec finish_save_error(t(), String.t()) :: t()
  def finish_save_error(%__MODULE__{} = state, message) when is_binary(message) do
    %{state | saving?: false, save_request_id: nil, save_error: message}
  end

  @doc "Clears the saving flag without modifying `save_error`."
  @spec clear_saving(t()) :: t()
  def clear_saving(%__MODULE__{} = state) do
    %{state | saving?: false, save_request_id: nil}
  end

  @doc "Sets the inline save error message shown in the wizard header."
  @spec set_save_error(t(), String.t()) :: t()
  def set_save_error(%__MODULE__{} = state, message) when is_binary(message) do
    %{state | save_error: message}
  end

  @doc "Clears any inline save error message."
  @spec clear_save_error(t()) :: t()
  def clear_save_error(%__MODULE__{} = state) do
    %{state | saving?: false, save_request_id: nil, save_error: ""}
  end

  @doc "Returns the display status text for `custom_font_status`."
  @spec custom_font_status_text(custom_font_status()) :: String.t()
  def custom_font_status_text(:empty), do: ""
  def custom_font_status_text(:found), do: "Found on this machine"

  def custom_font_status_text(:not_found),
    do: "Font not found on this machine; previewing fallback"

  @doc "Returns semantic `FontOption` entries combining bundled and frontend-reported monospace families."
  @spec font_options(t()) :: [FontOption.t()]
  def font_options(%__MODULE__{} = state) do
    bundled = bundled_fonts()
    available_lower = MapSet.new(state.available_fonts, &String.downcase/1)
    bundled_lower = MapSet.new(bundled, &String.downcase/1)
    base_names = bundled ++ state.available_fonts

    all_names =
      if fallback_option_needed?(state) do
        base_names
        |> Enum.concat([@fallback_font])
        |> Enum.uniq_by(&String.downcase/1)
      else
        Enum.uniq_by(base_names, &String.downcase/1)
      end

    selected_lower = String.downcase(String.trim(state.font_family))

    Enum.map(all_names, fn name ->
      lower = String.downcase(name)

      %FontOption{
        name: name,
        bundled?: MapSet.member?(bundled_lower, lower),
        installed?: MapSet.member?(available_lower, lower),
        selected?: not state.custom_font_selected? and lower == selected_lower
      }
    end)
  end

  @doc "Returns the semantic Step 2 code sample preview lines."
  @spec sample_lines() :: [ConfigPreviewLine.t()]
  def sample_lines do
    [
      %ConfigPreviewLine{
        line_number: 41,
        is_active_step?: true,
        twist_kind: :none,
        tokens: [
          %Token{text: "def ", tone: :syntax_keyword},
          %Token{text: "classify", tone: :syntax_function},
          %Token{text: "(status, headers) ", tone: :syntax_variable},
          %Token{text: "when ", tone: :syntax_keyword},
          %Token{text: "status ", tone: :syntax_variable},
          %Token{text: ">= ", tone: :syntax_operator},
          %Token{text: "429 ", tone: :syntax_number},
          %Token{text: "do", tone: :syntax_keyword}
        ]
      },
      %ConfigPreviewLine{
        line_number: 42,
        is_active_step?: true,
        twist_kind: :head,
        tokens: [
          %Token{text: "  headers ", tone: :syntax_variable},
          %Token{text: "|> ", tone: :syntax_operator},
          %Token{text: "retry_after_ms()", tone: :syntax_function},
          %Token{text: " |> ", tone: :syntax_operator},
          %Token{text: "case ", tone: :syntax_keyword},
          %Token{text: "do", tone: :syntax_keyword}
        ]
      },
      %ConfigPreviewLine{
        line_number: 43,
        is_active_step?: true,
        twist_kind: :body,
        tokens: [
          %Token{text: "    {:ok, ms} ", tone: :syntax_variable},
          %Token{text: "when ", tone: :syntax_keyword},
          %Token{text: "ms ", tone: :syntax_variable},
          %Token{text: "!= ", tone: :syntax_operator},
          %Token{text: "0 ", tone: :syntax_number},
          %Token{text: "-> ", tone: :syntax_operator},
          %Token{text: "{:retry_in, ms}", tone: :syntax_string}
        ]
      },
      %ConfigPreviewLine{
        line_number: 44,
        is_active_step?: true,
        twist_kind: :last,
        tokens: [
          %Token{text: "    :none ", tone: :syntax_constant},
          %Token{text: "-> ", tone: :syntax_operator},
          %Token{text: "{:backoff, jitter()}", tone: :syntax_string}
        ]
      },
      %ConfigPreviewLine{
        line_number: 45,
        is_active_step?: true,
        twist_kind: :none,
        tokens: [
          %Token{text: "  end", tone: :syntax_keyword}
        ]
      },
      %ConfigPreviewLine{
        line_number: 46,
        is_active_step?: true,
        twist_kind: :none,
        tokens: [
          %Token{text: "end", tone: :syntax_keyword}
        ]
      }
    ]
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec gui_launch?(first_run_facts()) :: boolean()
  defp gui_launch?(facts) do
    facts.gui? and
      facts.backend != :headless and
      facts.backend != :tui and
      not Map.get(facts, :storyboard?, false) and
      not Map.get(facts, :driver?, false)
  end

  @spec no_cli_targets?(first_run_facts()) :: boolean()
  defp no_cli_targets?(facts) do
    is_nil(facts.startup_file) and is_nil(facts.startup_directory)
  end

  @spec no_existing_config?(first_run_facts()) :: boolean()
  defp no_existing_config?(facts) do
    not File.exists?(facts.config_path) and not File.exists?(facts.gui_settings_path)
  end

  @spec no_prior_usage?(first_run_facts()) :: boolean()
  defp no_prior_usage?(facts) do
    facts.known_projects == [] and not saved_sessions_exist?(facts.session_dir)
  end

  @spec saved_sessions_exist?(String.t()) :: boolean()
  defp saved_sessions_exist?(session_dir) when is_binary(session_dir) do
    global_session = Path.join(session_dir, "session.json")
    projects_dir = Path.join(session_dir, "projects")

    File.exists?(global_session) or
      case File.ls(projects_dir) do
        {:ok, [_ | _]} -> true
        _empty_or_missing -> false
      end
  end

  @spec parse_step_id([step_id()], String.t()) :: {:ok, step_id()} | :error
  defp parse_step_id(steps, raw) do
    case Enum.find(steps, &(Atom.to_string(&1) == raw)) do
      nil -> :error
      step -> {:ok, step}
    end
  end

  @spec reconcile_font_choice(
          origin(),
          String.t(),
          String.t(),
          boolean(),
          [String.t()],
          boolean()
        ) :: {String.t(), boolean(), String.t()}
  defp reconcile_font_choice(
         _origin,
         font_family,
         custom_text,
         true,
         _available_fonts,
         _reported?
       ),
       do: {font_family, true, custom_text}

  defp reconcile_font_choice(_origin, font_family, custom_text, false, _available_fonts, false),
    do: {font_family, false, custom_text}

  defp reconcile_font_choice(origin, font_family, custom_text, false, available_fonts, true) do
    if font_listed?(font_family, available_fonts) do
      {font_family, false, custom_text}
    else
      reconcile_missing_font(origin, font_family, available_fonts)
    end
  end

  @spec reconcile_missing_font(origin(), String.t(), [String.t()]) ::
          {String.t(), boolean(), String.t()}
  defp reconcile_missing_font(:first_run, _font_family, [first_available | _rest]),
    do: {first_available, false, ""}

  defp reconcile_missing_font(:first_run, _font_family, []),
    do: {@fallback_font, false, ""}

  defp reconcile_missing_font(:setup, font_family, _available_fonts),
    do: {font_family, true, font_family}

  @spec fallback_option_needed?(t()) :: boolean()
  defp fallback_option_needed?(%__MODULE__{fonts_reported?: true, available_fonts: []}),
    do: true

  defp fallback_option_needed?(%__MODULE__{font_family: font_family}) do
    String.downcase(String.trim(font_family)) == String.downcase(@fallback_font)
  end

  @spec font_listed?(String.t(), [String.t()]) :: boolean()
  defp font_listed?(font_family, available_fonts) do
    target = String.downcase(String.trim(font_family))
    known = bundled_fonts() ++ available_fonts

    target == String.downcase(@fallback_font) or
      Enum.any?(known, &(String.downcase(String.trim(&1)) == target))
  end

  @spec compute_font_status(String.t(), [String.t()]) :: custom_font_status()
  defp compute_font_status(text, available_fonts) do
    trimmed = String.trim(text)

    cond do
      trimmed == "" ->
        :empty

      Enum.any?(available_fonts, &(String.downcase(&1) == String.downcase(trimmed))) ->
        :found

      true ->
        :not_found
    end
  end
end
