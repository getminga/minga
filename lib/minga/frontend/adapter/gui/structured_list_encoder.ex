defmodule Minga.Frontend.Adapter.GUI.StructuredListEncoder do
  @moduledoc "Emits resident rows once per `(surface_id, instance_id, offer)`, incremental appends (`replace_rows = 2`) for append streams, and metadata-only updates (`replace_rows = 0`)."

  alias Minga.Frontend.Adapter.GUI.{Caches, EmptyListWire}
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.StructuredList
  alias Minga.RenderModel.UI.StructuredList.{Banner, Control, Hint, Row, Sample}

  @empty_banner %{id: 0, tone: :none, message: "", action_id: "", action_label: ""}

  @doc "Encodes one or more structured lists, returning commands in input order and updated caches."
  @spec encode([StructuredList.t()] | StructuredList.t(), Caches.t()) ::
          {[binary()] | binary() | nil, Caches.t()}
  def encode(models, %Caches{} = caches) when is_list(models) do
    current_keys = MapSet.new(models, &{&1.surface_id, &1.instance_id})
    {hide_cmds, caches} = hide_removed_extension_sidebars(current_keys, caches)

    {cmds, caches} =
      Enum.reduce(models, {hide_cmds, caches}, fn model, {acc, cache_acc} ->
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

  @spec hide_removed_extension_sidebars(
          MapSet.t({StructuredList.surface_id(), non_neg_integer()}),
          Caches.t()
        ) :: {[binary()], Caches.t()}
  defp hide_removed_extension_sidebars(current_keys, %Caches{} = caches) do
    removed =
      caches.last_structured_lists
      |> Map.keys()
      |> Enum.filter(fn {surface_id, _instance_id} = key ->
        surface_id == :extension_sidebar and not MapSet.member?(current_keys, key)
      end)
      |> Enum.sort()

    Enum.reduce(removed, {[], caches}, fn {surface_id, instance_id} = key, {acc, cache_acc} ->
      {:snapshot, {_, placement, _}, _} = Map.fetch!(cache_acc.last_structured_lists, key)
      cmd = encode_command(StructuredList.hidden(surface_id, placement, instance_id), 1, [])
      next_cache = Map.delete(cache_acc.last_structured_lists, key)
      {[cmd | acc], %{cache_acc | last_structured_lists: next_cache}}
    end)
  end

  @spec encode_one(StructuredList.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  defp encode_one(%StructuredList{} = model, %Caches{} = caches) do
    key = {model.surface_id, model.instance_id}
    prior = Map.get(caches.last_structured_lists, key)

    case plan(model, prior) do
      :noop ->
        {nil, caches}

      {:noop, next_cursor} ->
        next_cache = Map.put(caches.last_structured_lists, key, next_cursor)
        {nil, %{caches | last_structured_lists: next_cache}}

      {replace_mode, rows, {:hidden}} when model.surface_id == :extension_sidebar ->
        next_cache = Map.delete(caches.last_structured_lists, key)

        {encode_command(model, replace_mode, rows), %{caches | last_structured_lists: next_cache}}

      {replace_mode, rows, next_cursor} ->
        next_cache = Map.put(caches.last_structured_lists, key, next_cursor)

        {encode_command(model, replace_mode, rows), %{caches | last_structured_lists: next_cache}}
    end
  end

  @spec plan(StructuredList.t(), tuple() | nil) ::
          :noop | {:noop, tuple()} | {0 | 1 | 2, [Row.t()], tuple()}
  # Keyframes start without retained lists. Only a resident snapshot needs a hide on a delta.
  defp plan(%StructuredList{surface_id: :snapshot_drawer, offer: 0}, nil), do: :noop
  defp plan(%StructuredList{offer: 0}, {:hidden}), do: :noop
  defp plan(%StructuredList{offer: 0}, _prior), do: {1, [], {:hidden}}

  defp plan(%StructuredList{surface_id: :snapshot_drawer} = model, prior),
    do: plan_snapshot(model, prior)

  defp plan(%StructuredList{rows: {:output, source}} = model, prior) do
    meta = metadata(model)
    last_id = source.last_id
    filter_key = source.filter_key
    next_cursor = {:output, filter_key, meta, last_id, source.first_retained_id}

    case prior do
      {:output, ^filter_key, ^meta, ^last_id, first} when first == source.first_retained_id ->
        :noop

      {:output, ^filter_key, prev_meta, since, prev_first} when since <= last_id ->
        new_rows =
          if since == last_id, do: [], else: StructuredList.output_rows_since(source, since)

        pruned? = prev_first != source.first_retained_id

        cond do
          new_rows == [] and prev_meta == meta and not pruned? ->
            {:noop, next_cursor}

          new_rows == [] and not pruned? ->
            {0, [], next_cursor}

          true ->
            {2, new_rows, next_cursor}
        end

      _ ->
        {1, StructuredList.output_rows_since(source, 0), next_cursor}
    end
  end

  defp plan(%StructuredList{rows: {:install_output, source}} = model, prior) do
    meta = metadata(model)
    last_id = if source.count == 0, do: 0, else: source.first_id + source.count - 1
    next_cursor = {:install_output, model.offer, meta, last_id, source.first_id}

    case prior do
      {:install_output, offer, ^meta, ^last_id, first}
      when offer == model.offer and first == source.first_id ->
        :noop

      {:install_output, offer, _prev_meta, sent, prev_first}
      when offer == model.offer and sent + 1 >= source.first_id ->
        new_rows = StructuredList.install_output_rows_from(source, sent + 1)

        if new_rows == [] and prev_first == source.first_id do
          {0, [], next_cursor}
        else
          {2, new_rows, next_cursor}
        end

      _ ->
        {1, StructuredList.install_output_rows_from(source, source.first_id), next_cursor}
    end
  end

  defp plan(%StructuredList{} = model, prior), do: plan_snapshot(model, prior)

  @spec plan_snapshot(StructuredList.t(), tuple() | nil) ::
          :noop | {0 | 1, [Row.t()], tuple()}
  defp plan_snapshot(%StructuredList{} = model, prior) do
    meta = {model.offer, model.placement, metadata(model)}
    rows_changed_key = rows_key(model)
    next_cursor = {:snapshot, meta, rows_changed_key}

    case prior do
      {:snapshot, ^meta, ^rows_changed_key} ->
        :noop

      {:snapshot, {offer, placement, _}, ^rows_changed_key}
      when offer == model.offer and placement == model.placement ->
        {0, [], next_cursor}

      _ ->
        {1, StructuredList.rows(model), next_cursor}
    end
  end

  @spec rows_key(StructuredList.t()) :: term()
  defp rows_key(%StructuredList{dep_key: dep_key}) when dep_key != nil, do: dep_key
  defp rows_key(%StructuredList{rows: {:diagnostics, rows}}), do: rows
  defp rows_key(%StructuredList{rows: {:quickfix, rows}}), do: rows
  defp rows_key(%StructuredList{rows: rows}), do: rows

  @spec metadata(StructuredList.t()) :: tuple()
  defp metadata(%StructuredList{} = model) do
    {model.offer, model.focused?, model.flags, model.status, model.status_label,
     model.height_percent, model.selected_id, model.current_id, model.marked_id, model.anchor_id,
     model.resume_generation, model.scroll_sequence, model.title, model.subtitle,
     model.footer_caption, model.hints, model.controls, model.banner, model.empty,
     model.first_retained_id}
  end

  @spec encode_command(StructuredList.t(), 0 | 1 | 2, [Row.t()]) :: binary()
  defp encode_command(%StructuredList{} = model, replace_mode, rows) do
    fields =
      if model.offer == 0 do
        %{
          surface_id: model.surface_id,
          instance_id: model.instance_id,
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
          banner: @empty_banner,
          empty: EmptyListWire.to_wire(nil),
          replace_rows: 1,
          first_retained_id: 0,
          rows: []
        }
      else
        %{
          surface_id: model.surface_id,
          instance_id: model.instance_id,
          placement: model.placement,
          offer: model.offer,
          focused: if(model.focused?, do: 1, else: 0),
          flags: model.flags,
          status: model.status,
          status_label: model.status_label,
          height_percent: model.height_percent,
          selected_id: model.selected_id,
          current_id: model.current_id,
          marked_id: model.marked_id,
          anchor_id: model.anchor_id,
          resume_generation: model.resume_generation,
          scroll_sequence: model.scroll_sequence,
          title: model.title,
          subtitle: model.subtitle,
          footer_caption: model.footer_caption,
          hints: Enum.map(model.hints, &hint/1),
          controls: Enum.map(model.controls, &control/1),
          banner: banner(model.banner),
          empty: EmptyListWire.to_wire(model.empty),
          replace_rows: replace_mode,
          first_retained_id: model.first_retained_id,
          rows: Enum.map(rows, &row/1)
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

  @spec control(Control.t()) :: map()
  defp control(%Control{} = control) do
    %{
      kind: control.kind,
      key: control.key,
      label: control.label,
      value: control.value,
      action_id: control.action_id,
      accessibility_label: control.accessibility_label,
      tone: control.tone,
      flags: control.flags
    }
  end

  @spec banner(Banner.t() | nil) :: map()
  defp banner(nil), do: @empty_banner

  defp banner(%Banner{} = banner) do
    %{
      id: banner.id,
      tone: banner.tone,
      message: banner.message,
      action_id: banner.action_id,
      action_label: banner.action_label
    }
  end

  @spec row(Row.t()) :: map()
  defp row(%Row{} = row) do
    %{
      id: row.id,
      parent_id: row.parent_id,
      depth: row.depth,
      glyph: row.glyph,
      tone: row.tone,
      flags: row.flags,
      icon: row.icon,
      title: row.title,
      subtitle: row.subtitle,
      badge: row.badge,
      meta: row.meta,
      samples: Enum.map(row.samples, fn %Sample{value: v} -> %{value: v} end),
      actions: Enum.map(row.actions, &control/1)
    }
  end
end
