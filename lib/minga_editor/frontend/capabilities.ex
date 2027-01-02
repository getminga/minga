defmodule MingaEditor.Frontend.Capabilities do
  @moduledoc """
  Frontend capabilities reported during the ready handshake.

  When a frontend starts, it sends a `ready` event with optional capability
  fields. The BEAM uses these to adapt rendering strategy: skipping image
  commands on terminals without image support, using native floating windows
  on GUIs, using native floating windows, etc.

  """

  import Bitwise, only: [band: 2]

  alias Minga.Core.WidthOracle
  alias Minga.Core.WidthOracle.Monospace
  alias MingaEditor.Frontend.ResourcePolicy

  @chrome_flag_has_header_bar 0x01

  defstruct frontend_type: :tui,
            color_depth: :rgb,
            unicode_width: :wcwidth,
            image_support: :none,
            float_support: :emulated,
            text_rendering: :monospace,
            semantic_ui: false,
            resource_policy: ResourcePolicy.unadvertised(),
            platform: :tui,
            presentation_boundary: :none,
            focus_evidence: :none,
            has_header_bar: false

  @type frontend_type :: :tui | :native_gui | :web
  @type color_depth :: :mono | :color_256 | :rgb
  @type unicode_width :: :wcwidth | :unicode_15
  @type image_support :: :none | :kitty | :sixel | :native
  @type float_support :: :emulated | :native
  @type text_rendering :: :monospace | :proportional
  @type platform :: :macos | :gtk4 | :tui | :web | :headless
  @type presentation_boundary :: :metal_drawable_completed | :beam_applied | :none
  @type focus_evidence :: :native_app_focus | :terminal_focus_reporting | :none

  @type t :: %__MODULE__{
          frontend_type: frontend_type(),
          color_depth: color_depth(),
          unicode_width: unicode_width(),
          image_support: image_support(),
          float_support: float_support(),
          text_rendering: text_rendering(),
          semantic_ui: boolean(),
          resource_policy: ResourcePolicy.t(),
          platform: platform(),
          presentation_boundary: presentation_boundary(),
          focus_evidence: focus_evidence(),
          has_header_bar: boolean()
        }

  @doc "Returns the default capabilities (TUI with full RGB, monospace)."
  @spec default() :: t()
  def default, do: %__MODULE__{}

  @doc "Returns default capabilities appropriate for a startup backend."
  @spec for_backend(atom()) :: t()
  def for_backend(:gui) do
    %__MODULE__{
      frontend_type: :native_gui,
      semantic_ui: true,
      platform: :macos,
      presentation_boundary: :metal_drawable_completed,
      focus_evidence: :native_app_focus
    }
  end

  def for_backend(:gtk) do
    %__MODULE__{
      frontend_type: :native_gui,
      semantic_ui: true,
      platform: :gtk4,
      presentation_boundary: :none,
      focus_evidence: :none
    }
  end

  def for_backend(:headless) do
    %__MODULE__{
      frontend_type: :tui,
      platform: :headless,
      presentation_boundary: :none,
      focus_evidence: :none
    }
  end

  def for_backend(:native_gui),
    do: with_backend(%__MODULE__{frontend_type: :native_gui, semantic_ui: true}, :native_gui)

  def for_backend(_backend), do: default()

  @doc "Refines decoded capabilities with the runtime frontend backend when the wire format predates platform fields."
  @spec with_backend(t(), atom()) :: t()
  def with_backend(%__MODULE__{} = caps, :gui) do
    %{
      caps
      | platform: :macos,
        presentation_boundary: :metal_drawable_completed,
        focus_evidence: :native_app_focus
    }
  end

  def with_backend(%__MODULE__{} = caps, :gtk) do
    %{caps | platform: :gtk4, presentation_boundary: :none, focus_evidence: :none}
  end

  def with_backend(%__MODULE__{frontend_type: :native_gui} = caps, :headless), do: caps

  def with_backend(%__MODULE__{} = caps, :headless) do
    %{caps | platform: :headless, presentation_boundary: :none, focus_evidence: :none}
  end

  def with_backend(%__MODULE__{} = caps, :tui) do
    %{caps | platform: :tui}
  end

  def with_backend(%__MODULE__{} = caps, _backend), do: caps

  @doc "Decodes capability fields, including the capability-format-2 resource-policy tail, format-3 platform tail, and format-4 chrome flags tail."
  @spec from_binary(binary()) :: t()
  def from_binary(data), do: from_binary(data, inferred_version(data))

  @doc "Decodes capability fields under the explicitly reported capability format version."
  @spec from_binary(binary(), non_neg_integer()) :: t()
  def from_binary(
        <<frontend_type::8, color_depth::8, unicode_width::8, image_support::8, float_support::8,
          text_rendering::8, semantic_ui::8, policy_version::8, max_frame_bytes::32,
          max_frame_commands::32, max_window_rows::32, platform::8, presentation_boundary::8,
          focus_evidence::8, chrome_flags::8>>,
        version
      )
      when version >= 4 do
    caps =
      from_fields(
        frontend_type,
        color_depth,
        unicode_width,
        image_support,
        float_support,
        text_rendering,
        semantic_ui,
        ResourcePolicy.new(
          policy_version,
          max_frame_bytes,
          max_frame_commands,
          max_window_rows
        )
      )

    %{
      caps
      | platform: decode_platform(platform),
        presentation_boundary: decode_presentation_boundary(presentation_boundary),
        focus_evidence: decode_focus_evidence(focus_evidence),
        has_header_bar: band(chrome_flags, @chrome_flag_has_header_bar) != 0
    }
  end

  def from_binary(
        <<frontend_type::8, color_depth::8, unicode_width::8, image_support::8, float_support::8,
          text_rendering::8, semantic_ui::8, policy_version::8, max_frame_bytes::32,
          max_frame_commands::32, max_window_rows::32, platform::8, presentation_boundary::8,
          focus_evidence::8>>,
        version
      )
      when version >= 3 do
    caps =
      from_fields(
        frontend_type,
        color_depth,
        unicode_width,
        image_support,
        float_support,
        text_rendering,
        semantic_ui,
        ResourcePolicy.new(
          policy_version,
          max_frame_bytes,
          max_frame_commands,
          max_window_rows
        )
      )

    %{
      caps
      | platform: decode_platform(platform),
        presentation_boundary: decode_presentation_boundary(presentation_boundary),
        focus_evidence: decode_focus_evidence(focus_evidence)
    }
  end

  def from_binary(
        <<frontend_type::8, color_depth::8, unicode_width::8, image_support::8, float_support::8,
          text_rendering::8, semantic_ui::8, policy_version::8, max_frame_bytes::32,
          max_frame_commands::32, max_window_rows::32>>,
        version
      )
      when version >= 2 do
    from_fields(
      frontend_type,
      color_depth,
      unicode_width,
      image_support,
      float_support,
      text_rendering,
      semantic_ui,
      ResourcePolicy.new(
        policy_version,
        max_frame_bytes,
        max_frame_commands,
        max_window_rows
      )
    )
  end

  def from_binary(
        <<frontend_type::8, color_depth::8, unicode_width::8, image_support::8, float_support::8,
          text_rendering::8, semantic_ui::8>>,
        _version
      ) do
    from_fields(
      frontend_type,
      color_depth,
      unicode_width,
      image_support,
      float_support,
      text_rendering,
      semantic_ui,
      ResourcePolicy.unadvertised()
    )
  end

  def from_binary(
        <<frontend_type::8, color_depth::8, unicode_width::8, image_support::8, float_support::8,
          text_rendering::8>>,
        _version
      ) do
    from_fields(
      frontend_type,
      color_depth,
      unicode_width,
      image_support,
      float_support,
      text_rendering,
      0,
      ResourcePolicy.unadvertised()
    )
  end

  def from_binary(_data, _version), do: default()

  @spec from_fields(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          ResourcePolicy.t()
        ) :: t()
  defp from_fields(
         frontend_type,
         color_depth,
         unicode_width,
         image_support,
         float_support,
         text_rendering,
         semantic_ui,
         resource_policy
       ) do
    decoded_frontend_type = decode_frontend_type(frontend_type)

    {platform, presentation_boundary, focus_evidence} =
      default_platform_meta(decoded_frontend_type)

    %__MODULE__{
      frontend_type: decoded_frontend_type,
      color_depth: decode_color_depth(color_depth),
      unicode_width: decode_unicode_width(unicode_width),
      image_support: decode_image_support(image_support),
      float_support: decode_float_support(float_support),
      text_rendering: decode_text_rendering(text_rendering),
      semantic_ui: semantic_ui != 0,
      resource_policy: resource_policy,
      platform: platform,
      presentation_boundary: presentation_boundary,
      focus_evidence: focus_evidence
    }
  end

  # ── Query helpers ──

  @doc "Returns true if the frontend is a native GUI (not a terminal)."
  @spec gui?(t()) :: boolean()
  def gui?(%__MODULE__{frontend_type: :native_gui}), do: true
  def gui?(%__MODULE__{}), do: false

  @doc "Returns true if the frontend can consume semantic render-model protocol commands."
  @spec semantic_ui?(t()) :: boolean()
  def semantic_ui?(%__MODULE__{semantic_ui: true}), do: true
  def semantic_ui?(%__MODULE__{}), do: false

  @doc "Returns true when the frontend reports native presentation completion acknowledgements."
  @spec supports_presented_wait?(t()) :: boolean()
  def supports_presented_wait?(%__MODULE__{presentation_boundary: :metal_drawable_completed}),
    do: true

  def supports_presented_wait?(%__MODULE__{}), do: false

  @doc "Returns true when the frontend handles native file-location actions (Reveal, Open in Terminal)."
  @spec supports_file_location_actions?(t()) :: boolean()
  def supports_file_location_actions?(%__MODULE__{
        frontend_type: :native_gui,
        platform: platform
      })
      when platform in [:macos, :gtk4],
      do: true

  def supports_file_location_actions?(%__MODULE__{}), do: false

  @doc "Returns true when the frontend advertises an app header bar (`chrome_flags` bit `0x01`)."
  @spec has_header_bar?(t()) :: boolean()
  def has_header_bar?(%__MODULE__{has_header_bar: true}), do: true
  def has_header_bar?(%__MODULE__{}), do: false

  @doc "Returns the safe production width oracle, monospace for now."
  @spec width_oracle(t()) :: WidthOracle.t()
  def width_oracle(%__MODULE__{}), do: %Monospace{}

  @doc "Returns a JSON-serializable map summary of the frontend's capabilities."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = caps) do
    %{
      "frontend_type" => Atom.to_string(caps.frontend_type),
      "platform" => Atom.to_string(caps.platform),
      "presentation_boundary" => Atom.to_string(caps.presentation_boundary),
      "focus_evidence" => Atom.to_string(caps.focus_evidence),
      "supports_presented_wait" => supports_presented_wait?(caps),
      "semantic_ui" => caps.semantic_ui,
      "color_depth" => Atom.to_string(caps.color_depth),
      "unicode_width" => Atom.to_string(caps.unicode_width),
      "image_support" => Atom.to_string(caps.image_support),
      "float_support" => Atom.to_string(caps.float_support),
      "text_rendering" => Atom.to_string(caps.text_rendering),
      "has_header_bar" => caps.has_header_bar
    }
  end

  # ── Decoders ──

  @spec inferred_version(binary()) :: non_neg_integer()
  defp inferred_version(data) when byte_size(data) == 24, do: 4
  defp inferred_version(data) when byte_size(data) == 23, do: 3
  defp inferred_version(data) when byte_size(data) == 20, do: 2
  defp inferred_version(_data), do: 1

  @spec default_platform_meta(frontend_type()) ::
          {platform(), presentation_boundary(), focus_evidence()}
  defp default_platform_meta(:tui), do: {:tui, :none, :none}
  defp default_platform_meta(:web), do: {:web, :none, :none}

  defp default_platform_meta(:native_gui) do
    if :os.type() == {:unix, :darwin} do
      {:macos, :metal_drawable_completed, :native_app_focus}
    else
      {:gtk4, :none, :none}
    end
  end

  @spec decode_platform(non_neg_integer()) :: platform()
  defp decode_platform(0), do: :tui
  defp decode_platform(1), do: :macos
  defp decode_platform(2), do: :gtk4
  defp decode_platform(3), do: :web
  defp decode_platform(4), do: :headless
  defp decode_platform(_), do: :tui

  @spec decode_presentation_boundary(non_neg_integer()) :: presentation_boundary()
  defp decode_presentation_boundary(0), do: :none
  defp decode_presentation_boundary(1), do: :beam_applied
  defp decode_presentation_boundary(2), do: :metal_drawable_completed
  defp decode_presentation_boundary(_), do: :none

  @spec decode_focus_evidence(non_neg_integer()) :: focus_evidence()
  defp decode_focus_evidence(0), do: :none
  defp decode_focus_evidence(1), do: :native_app_focus
  defp decode_focus_evidence(2), do: :terminal_focus_reporting
  defp decode_focus_evidence(_), do: :none

  @spec decode_frontend_type(non_neg_integer()) :: frontend_type()
  defp decode_frontend_type(0), do: :tui
  defp decode_frontend_type(1), do: :native_gui
  defp decode_frontend_type(2), do: :web
  defp decode_frontend_type(_), do: :tui

  @spec decode_color_depth(non_neg_integer()) :: color_depth()
  defp decode_color_depth(0), do: :mono
  defp decode_color_depth(1), do: :color_256
  defp decode_color_depth(2), do: :rgb
  defp decode_color_depth(_), do: :rgb

  @spec decode_unicode_width(non_neg_integer()) :: unicode_width()
  defp decode_unicode_width(0), do: :wcwidth
  defp decode_unicode_width(1), do: :unicode_15
  defp decode_unicode_width(_), do: :wcwidth

  @spec decode_image_support(non_neg_integer()) :: image_support()
  defp decode_image_support(0), do: :none
  defp decode_image_support(1), do: :kitty
  defp decode_image_support(2), do: :sixel
  defp decode_image_support(3), do: :native
  defp decode_image_support(_), do: :none

  @spec decode_float_support(non_neg_integer()) :: float_support()
  defp decode_float_support(0), do: :emulated
  defp decode_float_support(1), do: :native
  defp decode_float_support(_), do: :emulated

  @spec decode_text_rendering(non_neg_integer()) :: text_rendering()
  defp decode_text_rendering(0), do: :monospace
  defp decode_text_rendering(1), do: :proportional
  defp decode_text_rendering(_), do: :monospace
end
