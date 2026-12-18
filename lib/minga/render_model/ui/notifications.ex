defmodule Minga.RenderModel.UI.Notifications do
  @moduledoc false

  @type level :: :info | :warning | :error | :success | :progress

  @type action :: %{
          id: String.t(),
          label: String.t(),
          key: String.t()
        }

  @typedoc "`:chips` draws the actions as button chips with short keys and no Messages button (docs/design/anatomy.md, \"Error card\")."
  @type style :: :standard | :chips

  @type notification_item :: %{
          optional(:style) => style(),
          id: String.t(),
          level: level(),
          title: String.t(),
          body: String.t(),
          source: String.t(),
          repeat_count: pos_integer(),
          actions: [action()],
          dismissable: boolean(),
          auto_dismiss_ms: non_neg_integer() | nil,
          created_at: integer(),
          updated_at: integer()
        }

  @type t :: %__MODULE__{
          items: [notification_item()]
        }

  @enforce_keys [:items]
  defstruct [:items]
end
