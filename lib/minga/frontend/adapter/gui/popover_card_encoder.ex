defmodule Minga.Frontend.Adapter.GUI.PopoverCardEncoder do
  @moduledoc "Encodes popover card surfaces (`gui_popover_card`, `0xBC`), caching per `{surface_id, card_id}` and emitting `offer: 0` hides for removed extension panels."

  import Bitwise, only: [band: 2, bnot: 1, bor: 2]

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.PopoverCard
  alias Minga.RenderModel.UI.PopoverCard.{Action, Block, Span}

  @payload_action_flag 0x80

  @doc "Encodes one or more popover cards, emitting commands in order and hiding disappearing extension panels."
  @spec encode([PopoverCard.t()] | PopoverCard.t(), Caches.t()) ::
          {[binary()] | binary() | nil, Caches.t()}
  def encode(cards, %Caches{} = caches) when is_list(cards) do
    current_keys = MapSet.new(cards, &{&1.surface_id, &1.card_id})

    {hide_cmds, caches} = hide_removed_extension_panels(current_keys, caches)

    {cmds, caches} =
      Enum.reduce(cards, {hide_cmds, caches}, fn card, {acc, cache_acc} ->
        case encode_one(card, cache_acc) do
          {nil, next_caches} -> {acc, next_caches}
          {cmd, next_caches} -> {[cmd | acc], next_caches}
        end
      end)

    case cmds do
      [] -> {nil, caches}
      _ -> {Enum.reverse(cmds), caches}
    end
  end

  def encode(%PopoverCard{} = card, %Caches{} = caches), do: encode_one(card, caches)

  @spec hide_removed_extension_panels(
          MapSet.t({PopoverCard.surface_id(), non_neg_integer()}),
          Caches.t()
        ) :: {[binary()], Caches.t()}
  defp hide_removed_extension_panels(current_keys, %Caches{} = caches) do
    removed =
      caches.last_popover_cards
      |> Map.keys()
      |> Enum.filter(fn {surface_id, _card_id} = key ->
        surface_id == :extension_panel and not MapSet.member?(current_keys, key)
      end)
      |> Enum.sort()

    Enum.reduce(removed, {[], caches}, fn {surface_id, card_id} = key, {acc, cache_acc} ->
      cmd = encode_command(PopoverCard.hidden(surface_id, card_id))
      next_map = Map.delete(cache_acc.last_popover_cards, key)
      {[cmd | acc], %{cache_acc | last_popover_cards: next_map}}
    end)
  end

  @spec encode_one(PopoverCard.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  defp encode_one(%PopoverCard{} = card, %Caches{} = caches) do
    key = {card.surface_id, card.card_id}
    fp = fingerprint(card)
    prior = Map.get(caches.last_popover_cards, key)

    cond do
      prior == fp ->
        {nil, caches}

      card.offer == 0 and card.surface_id == :extension_panel ->
        next_map = Map.delete(caches.last_popover_cards, key)
        {encode_command(card), %{caches | last_popover_cards: next_map}}

      true ->
        next_map = Map.put(caches.last_popover_cards, key, fp)
        {encode_command(card), %{caches | last_popover_cards: next_map}}
    end
  end

  @spec fingerprint(PopoverCard.t()) :: term()
  defp fingerprint(%PopoverCard{offer: 0}), do: :hidden
  defp fingerprint(%PopoverCard{} = card), do: card

  @doc "Encodes one `%PopoverCard{}` into a framed `gui_popover_card` (`0xBC`) command binary."
  @spec encode_command(PopoverCard.t()) :: binary()
  def encode_command(%PopoverCard{} = card) do
    payload_actions = payload_actions(card)

    fields =
      if card.offer == 0 do
        %{
          surface_id: card.surface_id,
          card_id: card.card_id,
          offer: 0,
          placement: :anchored_above,
          size_hint: :medium,
          extent_kind: :auto,
          extent_value: 0,
          anchor_row: 0,
          anchor_col: 0,
          focused: 0,
          flags: 0,
          scroll_offset: 0,
          title: "",
          subtitle: "",
          badge: "",
          actions: [],
          blocks: [],
          chrome_anchor: :none
        }
      else
        %{
          surface_id: card.surface_id,
          card_id: card.card_id,
          offer: card.offer,
          placement: card.placement,
          size_hint: card.size_hint,
          extent_kind: card.extent_kind,
          extent_value: card.extent_value,
          anchor_row: card.anchor_row,
          anchor_col: card.anchor_col,
          focused: if(card.focused?, do: 1, else: 0),
          flags: declaration_flags(card.flags, payload_actions),
          scroll_offset: card.scroll_offset,
          title: card.title,
          subtitle: card.subtitle,
          badge: card.badge,
          actions: Enum.map(card.actions, &action/1),
          blocks: Enum.map(card.blocks, &block/1),
          chrome_anchor: card.chrome_anchor,
          payload_actions: payload_actions
        }
      end

    payload = fields |> Encode.encode_gui_popover_card() |> :erlang.iolist_to_binary()

    :gui_popover_card
    |> Writer.new()
    |> Writer.uint8(:opcode, Opcodes.gui_popover_card())
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec payload_actions(PopoverCard.t()) :: [map()]
  defp payload_actions(
         %PopoverCard{surface_id: :extension_panel, card_id: id, offer: offer} = card
       )
       when id > 0 and offer > 0 do
    card.actions
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%Action{native_input: :simple}, _index} ->
        []

      {%Action{action_id: action_id, native_input: {:payload, row_id, aux_id, payload}}, index}
      when action_id != "" ->
        [%{action_index: index, row_id: row_id, aux_id: aux_id, payload: payload}]

      _ineligible ->
        raise ArgumentError, "a payload needs an offered extension panel footer action"
    end)
  end

  defp payload_actions(card) do
    if Enum.any?(card.actions, &(&1.native_input != :simple)) do
      raise ArgumentError, "a payload needs a visible extension panel"
    end

    []
  end

  @spec declaration_flags(byte(), [map()]) :: byte()
  defp declaration_flags(flags, []), do: band(flags, bnot(@payload_action_flag))
  defp declaration_flags(flags, [_ | _]), do: bor(flags, @payload_action_flag)

  @spec action(Action.t()) :: map()
  defp action(%Action{} = action) do
    %{
      action_id: action.action_id,
      label: action.label,
      key: action.key,
      accessibility_label: action.accessibility_label,
      tone: action.tone
    }
  end

  @spec block(Block.t()) :: map()
  defp block(%Block{} = block) do
    %{
      kind: block.kind,
      tone: block.tone,
      flags: block.flags,
      level: block.level,
      value: block.value,
      id: block.id,
      label: block.label,
      text: block.text,
      spans: Enum.map(block.spans, &span/1),
      cells: Enum.map(block.cells, &%{text: &1})
    }
  end

  @spec span(Span.t()) :: map()
  defp span(%Span{} = span) do
    %{
      tone: span.tone,
      flags: span.flags,
      link_id: span.link_id,
      text: span.text
    }
  end
end
