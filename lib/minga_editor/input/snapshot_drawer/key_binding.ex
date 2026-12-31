defmodule MingaEditor.Input.SnapshotDrawer.KeyBinding do
  @moduledoc "The minimum immutable keyboard projection carried beside an admitted native frame."

  alias Minga.RenderModel.UI.StructuredList
  alias Minga.RenderModel.UI.StructuredList.{Control, Row}

  @enforce_keys [:offer, :selected_id, :row, :controls, :empty, :policy, :mode]
  defstruct @enforce_keys

  @type policy :: {:visit | :first_action, %{non_neg_integer() => String.t()}}
  @type t :: %__MODULE__{
          offer: pos_integer(),
          selected_id: non_neg_integer(),
          row: Row.t() | nil,
          controls: [Control.t()],
          empty: Minga.RenderModel.UI.EmptyList.t() | nil,
          policy: policy(),
          mode: atom()
        }
  @type frame_binding :: t() | :unowned | :unchanged
  @type displayed :: t() | :unowned | :unknown | :legacy
  @type executable_intent :: {:action, pos_integer(), String.t(), non_neg_integer()} | :miss
  @type intent :: executable_intent() | :same_selection

  @doc "Captures the selected row and offered controls in the actual frame, not a later Editor state."
  @spec project([StructuredList.t()] | nil, policy(), atom()) :: frame_binding()
  def project(lists, policy, mode) do
    case Enum.find(lists || [], &(&1.surface_id == :snapshot_drawer and &1.focused?)) do
      %StructuredList{offer: offer} = list when offer > 0 ->
        %__MODULE__{
          offer: offer,
          selected_id: list.selected_id,
          row: Enum.find(list.rows, &(&1.id == list.selected_id)),
          controls: list.controls,
          empty: list.empty,
          policy: policy,
          mode: mode
        }

      _unowned ->
        :unowned
    end
  end

  @doc "Keys that can act in an unknown surviving snapshot drawer, outside established modal input."
  @spec ambiguous?(non_neg_integer(), non_neg_integer()) :: boolean()
  def ambiguous?(cp, 0)
      when cp in [9, 13, 27, 57_352, 57_353, 0xF700, 0xF701] or cp in ?1..?4 or
             cp in ~c"/aAcdefgijkmopqrRsuxU.",
      do: true

  def ambiguous?(cp, 0x02) when cp in [?j, ?k, ?n, ?p], do: true
  def ambiguous?(_cp, _mods), do: false

  @doc "Passive navigation advances the ordered selection without acting on a row."
  @spec navigation?(non_neg_integer(), non_neg_integer()) :: boolean()
  def navigation?(cp, 0), do: cp in [?j, ?k, 57_352, 57_353, 0xF700, 0xF701]
  def navigation?(cp, 0x02), do: cp in [?j, ?k, ?n, ?p]
  def navigation?(_cp, _mods), do: false

  @doc "Whether the known displayed drawer would consume a key even without an action."
  @spec owns_key?(t(), non_neg_integer(), non_neg_integer()) :: boolean()
  def owns_key?(binding, cp, mods) do
    active_filter?(binding.controls) or navigation?(cp, mods) or
      binding.mode not in [:normal, :cua] or
      (mods == 0 and cp != ?\s and (cp != ?: or binding.mode != :normal))
  end

  @doc "Allows ordered filter completion only with the archived field's own offer."
  @spec filter_key(t(), non_neg_integer(), non_neg_integer()) :: executable_intent()
  def filter_key(binding, 13, 0), do: filter_action(binding, "finish_filter")
  def filter_key(binding, 27, 0), do: filter_action(binding, "clear_filter")
  def filter_key(_binding, _cp, _mods), do: :miss

  @doc "Resolves a key from an archived projection; failed owned lookups never try a live row."
  @spec intent(t(), non_neg_integer(), non_neg_integer()) :: intent()
  def intent(binding, cp, mods) do
    if active_filter?(binding.controls), do: :miss, else: resolve(binding, cp, mods)
  end

  @spec resolve(t(), non_neg_integer(), non_neg_integer()) :: intent()
  defp resolve(binding, 13, 0), do: primary(binding)

  defp resolve(binding, 27, 0) do
    if clear_offered?(binding) do
      filter_key(binding, 27, 0)
    else
      case Enum.find(binding.controls, &(&1.action_id == "close")) do
        nil -> :miss
        close -> offered(binding.offer, close, 0)
      end
    end
  end

  defp resolve(binding, cp, 0) when cp in 32..126 do
    label = <<cp>>
    {_primary, shortcuts} = binding.policy

    case keyed_target(binding, label, Map.get(shortcuts, cp)) do
      :unbound -> :same_selection
      result -> result
    end
  end

  defp resolve(_binding, _cp, _mods), do: :same_selection

  @spec primary(t()) :: intent()
  defp primary(%__MODULE__{empty: %{actions: actions, selected: selected}} = binding) do
    empty_action(binding, Enum.at(actions, selected))
  end

  defp primary(
         %__MODULE__{policy: {:first_action, _}, row: %{actions: [action | _], id: row}} = binding
       ),
       do: offered(binding.offer, action, row)

  defp primary(%__MODULE__{policy: {:visit, _}, row: %{id: row, flags: flags}} = binding) do
    if Bitwise.band(flags, StructuredList.row_actionable()) != 0 and
         Bitwise.band(flags, StructuredList.row_section_header()) == 0,
       do: {:action, binding.offer, "visit", row},
       else: :miss
  end

  defp primary(_binding), do: :miss

  @spec keyed_target(t(), String.t(), String.t() | nil) :: intent() | :unbound
  defp keyed_target(binding, key, shortcut) do
    case Enum.find(binding.controls, &(&1.key == key and &1.action_id != "set_query")) do
      nil -> keyed_row_or_empty(binding, key, shortcut)
      action -> offered(binding.offer, action, 0)
    end
  end

  @spec keyed_row_or_empty(t(), String.t(), String.t() | nil) :: intent() | :unbound
  defp keyed_row_or_empty(%__MODULE__{row: %Row{} = row} = binding, key, shortcut) do
    case Enum.find(row.actions, &(&1.key == key or &1.action_id == shortcut)) do
      nil when is_binary(shortcut) -> :miss
      nil -> :unbound
      action -> offered(binding.offer, action, row.id)
    end
  end

  defp keyed_row_or_empty(%__MODULE__{empty: %{actions: actions}} = binding, key, shortcut) do
    case Enum.find(actions, &(&1.key == key)) do
      nil when is_binary(shortcut) -> :miss
      nil -> :unbound
      action -> empty_action(binding, action)
    end
  end

  defp keyed_row_or_empty(_binding, _key, nil), do: :unbound
  defp keyed_row_or_empty(_binding, _key, _shortcut), do: :miss

  @spec offered(pos_integer(), Control.t(), non_neg_integer()) :: intent()
  defp offered(offer, %{action_id: id, flags: flags}, row) do
    if id != "" and Bitwise.band(flags, StructuredList.control_disabled()) == 0,
      do: {:action, offer, id, row},
      else: :miss
  end

  @spec active_filter?([Control.t()]) :: boolean()
  defp active_filter?(controls) do
    Enum.any?(controls, fn control ->
      control.kind == :filter and control.action_id == "set_query" and
        Bitwise.band(control.flags, StructuredList.control_active()) != 0
    end)
  end

  @spec clear_offered?(t()) :: boolean()
  defp clear_offered?(binding) do
    {_primary, shortcuts} = binding.policy

    (Map.get(shortcuts, 27) == "clear_filter" and
       Enum.any?(binding.controls, &(&1.action_id == "set_query" and &1.value != ""))) or
      (binding.empty != nil and
         Enum.any?(binding.empty.actions, &(&1.id == "clear_filter" and &1.key == "Esc")))
  end

  @spec empty_action(t(), Minga.RenderModel.UI.EmptyList.Action.t() | nil) :: executable_intent()
  defp empty_action(binding, %{id: "clear_filter"}), do: filter_action(binding, "clear_filter")
  defp empty_action(binding, %{id: id}), do: {:action, binding.offer, id, 0}
  defp empty_action(_binding, nil), do: :miss

  @spec filter_action(t(), String.t()) :: executable_intent()
  defp filter_action(binding, action) do
    with %{value: value} <- Enum.find(binding.controls, &(&1.action_id == "filter_offer")),
         {offer, ""} when offer > 0 <- Integer.parse(value) do
      {:action, offer, action, 0}
    else
      _absent -> :miss
    end
  end
end
