defmodule Minga.Frontend.Adapter.GUI.StructuredListEncoder do
  @moduledoc "Emits resident rows once per `(surface_id, offer)` and sends metadata-only updates within that offer."

  alias Minga.Frontend.Adapter.GUI.{Caches, EmptyListWire}
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.StructuredList
  alias Minga.RenderModel.UI.StructuredList.{Hint, Row}

  @doc "Encodes one or more structured lists, returning commands in input order and updated caches."
  @spec encode([StructuredList.t()] | StructuredList.t(), Caches.t()) ::
          {[binary()] | binary() | nil, Caches.t()}
  def encode(models, %Caches{} = caches) when is_list(models) do
    {cmds, caches} =
      Enum.reduce(models, {[], caches}, fn model, {acc, cache_acc} ->
        case encode_one(model, cache_acc) do
          {nil, next_caches} -> {acc, next_caches}
          {cmd, next_caches} -> {[cmd | acc], next_caches}
        end
      end)

    case cmds do
      [] -> {nil, caches}
      _ -> {Enum.reverse(cmds), caches}
    end
  end

  def encode(%StructuredList{} = model, %Caches{} = caches), do: encode_one(model, caches)

  @spec encode_one(StructuredList.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  defp encode_one(%StructuredList{} = model, %Caches{} = caches) do
    meta = metadata(model)
    prior = Map.get(caches.last_structured_lists, model.surface_id)

    case prior do
      ^meta ->
        {nil, caches}

      _ ->
        replace_rows? = prior == nil or elem(prior, 0) != model.offer or model.offer == 0
        next_cache = Map.put(caches.last_structured_lists, model.surface_id, meta)

        {encode_command(model, replace_rows?), %{caches | last_structured_lists: next_cache}}
    end
  end

  @spec metadata(StructuredList.t()) :: tuple()
  defp metadata(%StructuredList{offer: 0}), do: {0, false, 0, 0, 0, "", [], nil}

  defp metadata(%StructuredList{} = model) do
    {model.offer, model.focused?, model.flags, model.selected_id, model.current_id, model.title,
     model.hints, model.empty}
  end

  @spec encode_command(StructuredList.t(), boolean()) :: binary()
  defp encode_command(%StructuredList{} = model, replace_rows?) do
    empty_banner = %{id: 0, tone: :none, message: "", action_id: "", action_label: ""}

    fields =
      if model.offer == 0 do
        %{
          surface_id: model.surface_id,
          instance_id: 0,
          placement: model.placement,
          offer: 0,
          focused: 0,
          flags: 0,
          status: :ready,
          status_label: "",
          height_percent: 0,
          selected_id: 0,
          current_id: 0,
          marked_id: 0,
          anchor_id: 0,
          resume_generation: 0,
          scroll_sequence: 0,
          title: "",
          subtitle: "",
          footer_caption: "",
          hints: [],
          controls: [],
          banner: empty_banner,
          empty: EmptyListWire.to_wire(nil),
          replace_rows: 1,
          first_retained_id: 0,
          rows: []
        }
      else
        %{
          surface_id: model.surface_id,
          instance_id: 0,
          placement: model.placement,
          offer: model.offer,
          focused: if(model.focused?, do: 1, else: 0),
          flags: model.flags,
          status: :ready,
          status_label: "",
          height_percent: 0,
          selected_id: model.selected_id,
          current_id: model.current_id,
          marked_id: 0,
          anchor_id: 0,
          resume_generation: 0,
          scroll_sequence: 0,
          title: model.title,
          subtitle: "",
          footer_caption: "",
          hints: Enum.map(model.hints, &hint/1),
          controls: [],
          banner: empty_banner,
          empty: EmptyListWire.to_wire(model.empty),
          replace_rows: if(replace_rows?, do: 1, else: 0),
          first_retained_id: 0,
          rows:
            if(replace_rows?, do: model |> StructuredList.rows() |> Enum.map(&row/1), else: [])
        }
      end

    payload = fields |> Encode.encode_gui_structured_list() |> :erlang.iolist_to_binary()

    :gui_structured_list
    |> Writer.new()
    |> Writer.uint8(:opcode, Opcodes.gui_structured_list())
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec hint(Hint.t()) :: map()
  defp hint(%Hint{} = hint) do
    %{
      key: hint.key,
      label: hint.label,
      action_id: hint.action_id,
      accessibility_label: hint.accessibility_label
    }
  end

  @spec row(Row.t()) :: map()
  defp row(%Row{} = row) do
    %{
      id: row.id,
      parent_id: 0,
      depth: 0,
      glyph: row.glyph,
      tone: row.tone,
      flags: row.flags,
      icon: "",
      title: row.title,
      subtitle: row.subtitle,
      badge: row.badge,
      meta: row.meta,
      samples: [],
      actions: []
    }
  end
end
