defmodule Minga.RenderModel.UI.Onboarding do
  @moduledoc """
  Semantic render model for the `Servus.` onboarding wizard (`gui_onboarding`, `0xBE`, #6085).

  Extensible via the ordered `steps` list (`[:keys, :appearance]` in Slice 1) so later slices add `:ai`, `:integrations`, and `:extras` without re-versioning the shell protocol. Carries only semantic roles and live-resolved shortcut labels (no raw RGB hex values and no protocol binaries).
  """

  alias Minga.RenderModel.UI.Onboarding.AiSection
  alias Minga.RenderModel.UI.Onboarding.AppearanceSection
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.ExtrasSection
  alias Minga.RenderModel.UI.Onboarding.FinishResult
  alias Minga.RenderModel.UI.Onboarding.Header
  alias Minga.RenderModel.UI.Onboarding.IntegrationsSection
  alias Minga.RenderModel.UI.Onboarding.KeysSection
  alias Minga.RenderModel.UI.Onboarding.Nav
  alias Minga.RenderModel.UI.Onboarding.Step

  @type t :: %__MODULE__{
          visible?: boolean(),
          step_index: non_neg_integer(),
          steps: [Step.t()],
          header: Header.t(),
          keys: KeysSection.t(),
          appearance: AppearanceSection.t(),
          config_preview_lines: [ConfigPreviewLine.t()],
          nav: Nav.t(),
          ai: AiSection.t(),
          finish: FinishResult.t(),
          font_selection_seq: non_neg_integer(),
          integrations: IntegrationsSection.t(),
          extras: ExtrasSection.t()
        }

  defstruct visible?: false,
            step_index: 0,
            steps: [],
            header: %Header{},
            keys: %KeysSection{},
            appearance: %AppearanceSection{},
            config_preview_lines: [],
            nav: %Nav{},
            ai: %AiSection{},
            finish: %FinishResult{},
            font_selection_seq: 0,
            integrations: %IntegrationsSection{},
            extras: %ExtrasSection{}

  @doc "Returns the hidden onboarding model."
  @spec hidden() :: t()
  def hidden, do: %__MODULE__{visible?: false}
end
