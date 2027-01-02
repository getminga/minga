defmodule Minga.RenderModel.UI.HeaderBar do
  @moduledoc "Semantic model for the window-scoped native GUI header bar (`gui_header_bar`, opcode `0xC7`)."

  import Bitwise, only: [bor: 2]

  @type project_kind :: :none | :project | :folder
  @type agent_state :: :needs_you | :working | :failed | :waiting | :to_review
  @type nodes_severity :: :healthy | :warning | :failure
  @type pane_toggle :: :left_sidebar | :bottom_drawer | :agent_split

  # Pane-toggle active bitmask (`docs/protocol_schema.toml`, `gui_header_bar`).
  @toggle_left_sidebar 0x01
  @toggle_bottom_drawer 0x02
  @toggle_agent_split 0x04

  defmodule AgentItem do
    @moduledoc "One session-wide Agents summary chip rendered in the header bar segmented control."

    @enforce_keys [:item_id, :state, :label]
    defstruct item_id: 0,
              state: :needs_you,
              label: "",
              compact_label: "",
              count: 0,
              target: ""

    @type t :: %__MODULE__{
            item_id: non_neg_integer(),
            state: Minga.RenderModel.UI.HeaderBar.agent_state(),
            label: String.t(),
            compact_label: String.t(),
            count: non_neg_integer(),
            target: String.t()
          }
  end

  @enforce_keys [:offer]
  defstruct offer: 0,
            hide_interactive_controls?: false,
            project_kind: :none,
            project_label: "",
            agent_items: [],
            connected_count: 0,
            degraded_severity: :healthy,
            has_configured_hosts?: false,
            pane_toggle_flags: 0

  @type t :: %__MODULE__{
          offer: non_neg_integer(),
          hide_interactive_controls?: boolean(),
          project_kind: project_kind(),
          project_label: String.t(),
          agent_items: [AgentItem.t()],
          connected_count: non_neg_integer(),
          degraded_severity: nodes_severity(),
          has_configured_hosts?: boolean(),
          pane_toggle_flags: byte()
        }

  @doc "Combines active pane toggle atoms into the wire bitmask."
  @spec pane_toggle_flags([pane_toggle()]) :: byte()
  def pane_toggle_flags(toggles) when is_list(toggles) do
    Enum.reduce(toggles, 0, fn
      :left_sidebar, acc -> bor(acc, @toggle_left_sidebar)
      :bottom_drawer, acc -> bor(acc, @toggle_bottom_drawer)
      :agent_split, acc -> bor(acc, @toggle_agent_split)
    end)
  end
end
