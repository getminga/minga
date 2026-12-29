defmodule Minga.Frontend.Adapter.GUI.EmptyStateEncoder do
  @moduledoc false

  import Bitwise

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.EmptyState
  alias Minga.RenderModel.UI.EmptyState.Item
  alias Minga.RenderModel.UI.EmptyState.Section

  @op_gui_empty_state Opcodes.gui_empty_state()

  # Wire ids for Home Hub v3 (payload version 3).
  # Section ids 0, 2, 3 and item kinds 0, 3 belong to retired v1 and stay retired.
  @place_ids %{outside: 0, project: 1, folder: 2}
  @provider_status_ids %{none: 0, connected: 1, installing: 2}
  @section_ids %{recent: 1, projects: 4, tasks: 5, next: 6, recent_chats: 7}
  @item_kinds %{recent_file: 1, action: 2, project: 4, task: 5, recent_chat: 6}
  @icon_kinds %{
    none: 0,
    file: 1,
    folder: 2,
    project: 3,
    chat: 4,
    action: 5,
    add: 6,
    git: 7,
    search: 8,
    tree: 9,
    switch: 10,
    sessions: 11,
    review: 12
  }
  @state_ids %{none: 0, needs_you: 1, working: 2, done: 3}
  @group_ids %{none: 0, active: 1, earlier: 2}
  @payload_version 3

  # Deprecated v2 wire ids kept solely so encode_command/1 matches the frozen v2 fixtures in test/support/protocol_golden/messages/chrome.ex.
  @v2_section_ids %{recent: 1, projects: 4, tasks: 5, next: 6}
  @v2_item_kinds %{recent_file: 1, action: 2, project: 4, task: 5}
  @v2_payload_version 2

  @doc "Maximum `gui_empty_state` (`0xA5`) payload length in bytes (`uint16`)."
  @spec max_payload_bytes() :: pos_integer()
  def max_payload_bytes, do: EmptyState.max_payload_bytes()

  @doc "Documented UTF-8 byte limit for `composer_text` inside a Home frame."
  @spec max_composer_bytes() :: pos_integer()
  def max_composer_bytes, do: EmptyState.max_composer_bytes()

  @doc "Maximum item count per section (`uint8`)."
  @spec max_section_items() :: pos_integer()
  def max_section_items, do: EmptyState.max_section_items()

  @doc "Returns the encoded v3 payload byte size for `model`."
  @spec payload_bytes(EmptyState.t()) :: non_neg_integer()
  def payload_bytes(%EmptyState{visible?: false}), do: 1
  def payload_bytes(%EmptyState{} = model), do: byte_size(encode_payload(model))

  @doc "Returns the encoded v3 wire byte size of a single Home item."
  @spec item_wire_bytes(Item.t()) :: pos_integer()
  def item_wire_bytes(%Item{} = item) do
    :gui_empty_state
    |> Writer.new()
    |> then(&encode_item(item, &1))
    |> Writer.finish()
    |> byte_size()
  end

  @spec encode(EmptyState.t() | nil, Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(nil, %Caches{} = caches), do: encode(%EmptyState{}, caches)

  def encode(%EmptyState{} = model, %Caches{} = caches) do
    key = cache_key(model)

    if key != caches.last_empty_state_dep_key do
      {encode_v3_command(model), %{caches | last_empty_state_dep_key: key}}
    else
      {nil, caches}
    end
  end

  @spec cache_key(EmptyState.t()) :: term()
  defp cache_key(%EmptyState{visible?: false}), do: :hidden
  defp cache_key(%EmptyState{dep_key: dep_key}) when dep_key != nil, do: dep_key
  defp cache_key(%EmptyState{} = model), do: model

  @doc """
  Encodes the deprecated v2 `gui_empty_state` frame.

  Production frames flow through `encode/2`, which emits Home Hub v3. This function stays on v2 solely so the frozen v2 golden fixtures in `test/support/protocol_golden/messages/chrome.ex` stay green until a spec-only follow-up PR removes those two v2 encoder assertions.
  """
  @spec encode_command(EmptyState.t()) :: binary()
  def encode_command(%EmptyState{visible?: false}) do
    <<@op_gui_empty_state, 1::16, 0::8>>
  end

  def encode_command(%EmptyState{} = model) do
    :gui_empty_state
    |> Writer.new()
    |> Writer.append(<<@op_gui_empty_state>>)
    |> Writer.payload16(:payload, encode_v2_payload(model))
    |> Writer.finish()
  end

  @spec encode_v2_payload(EmptyState.t()) :: binary()
  defp encode_v2_payload(%EmptyState{} = model) do
    writer =
      :gui_empty_state
      |> Writer.new()
      |> Writer.uint8(:payload_version, @v2_payload_version)
      |> Writer.string16(:title, model.title)
      |> Writer.string16(:path, model.path)
      |> Writer.string16(:status, model.status)
      |> Writer.string16(:note, model.note)
      |> Writer.string8(:focused_id, model.focused_id || "")
      |> Writer.uint8(:section_count, Enum.count(model.sections))

    model.sections
    |> Enum.reduce(writer, &encode_v2_section/2)
    |> Writer.finish()
  end

  @spec encode_v2_section(Section.t(), Writer.t()) :: Writer.t()
  defp encode_v2_section(%Section{} = section, %Writer{} = writer) do
    writer =
      writer
      |> Writer.uint8(:section_id, Map.fetch!(@v2_section_ids, section.id))
      |> Writer.string8(:section_title, section.title)
      |> Writer.string16(:section_empty, section.empty)
      |> Writer.uint8(:section_item_count, Enum.count(section.items))

    Enum.reduce(section.items, writer, &encode_v2_item/2)
  end

  @spec encode_v2_item(Item.t(), Writer.t()) :: Writer.t()
  defp encode_v2_item(%Item{} = item, %Writer{} = writer) do
    writer
    |> Writer.uint8(:item_kind, Map.fetch!(@v2_item_kinds, item.kind))
    |> Writer.string8(:item_id, item.id)
    |> Writer.string16(:item_label, item.label)
    |> Writer.string16(:item_detail, item.detail)
    |> Writer.string16(:item_meta, item.meta)
    |> Writer.string8(:item_jump_key, item.jump_key || "")
    |> Writer.string8(:item_chord, item.chord)
    |> Writer.string8(:item_icon, item.icon)
    |> Writer.uint32(:item_icon_color, item.icon_color)
    |> Writer.string8(:item_state, v2_state_name(item.state))
  end

  @spec v2_state_name(atom() | nil) :: String.t()
  defp v2_state_name(nil), do: ""
  defp v2_state_name(state) when is_atom(state), do: Atom.to_string(state)

  @spec encode_v3_command(EmptyState.t()) :: binary()
  defp encode_v3_command(%EmptyState{visible?: false}) do
    <<@op_gui_empty_state, 1::16, 0::8>>
  end

  defp encode_v3_command(%EmptyState{} = model) do
    :gui_empty_state
    |> Writer.new()
    |> Writer.append(<<@op_gui_empty_state>>)
    |> Writer.payload16(:payload, encode_payload(model))
    |> Writer.finish()
  end

  @spec encode_payload(EmptyState.t()) :: binary()
  defp encode_payload(%EmptyState{} = model) do
    writer =
      :gui_empty_state
      |> Writer.new()
      |> Writer.uint8(:payload_version, @payload_version)
      |> Writer.uint8(:place, Map.fetch!(@place_ids, model.place))
      |> Writer.string16(:title, model.title)
      |> Writer.string16(:path, model.path)
      |> Writer.string8(:project_icon, model.project_icon)
      |> Writer.string16(:git_branch, model.git_branch)
      |> Writer.uint32(:git_changed_count, model.git_changed_count)
      |> Writer.string8(:last_commit_age, model.last_commit_age)
      |> Writer.string16(:folder_note, model.folder_note)
      |> Writer.uint16(:needs_you_count, model.needs_you_count)
      |> Writer.uint16(:working_count, model.working_count)
      |> Writer.string16(:review_label, model.review_label)
      |> Writer.string8(:review_shortcut, model.review_shortcut)
      |> Writer.string16(:status, model.status)
      |> Writer.string16(:note, model.note)
      |> Writer.string8(:focused_id, model.focused_id || "")
      |> Writer.uint8(:composer_focused, bool_byte(model.composer_focused?))
      |> Writer.string16(:composer_text, model.composer_text)
      |> Writer.string8(:composer_target_label, model.composer_target_label)
      |> Writer.uint8(:composer_is_scratch, bool_byte(model.composer_is_scratch?))
      |> Writer.string16(:composer_placeholder, model.composer_placeholder)
      |> Writer.string8(:composer_focus_hint, model.composer_focus_hint)
      |> Writer.string16(:model_label, model.model_label)
      |> Writer.string8(:thinking_label, model.thinking_label)
      |> Writer.uint8(:provider_status, Map.fetch!(@provider_status_ids, model.provider_status))
      |> Writer.string16(:installing_label, model.installing_label)
      |> Writer.uint8(:section_count, Enum.count(model.sections))

    writer = Enum.reduce(model.sections, writer, &encode_section/2)

    writer =
      if model.composer_generation != 0 or model.composer_acknowledged_edit_seq != 0 or
           model.composer_image_offer != 0 do
        writer
        |> Writer.uint32(:composer_generation, model.composer_generation)
        |> Writer.uint32(:composer_acknowledged_edit_seq, model.composer_acknowledged_edit_seq)
      else
        writer
      end

    writer =
      if model.composer_image_offer != 0 do
        writer
        |> Writer.uint64(:composer_image_offer, model.composer_image_offer)
        |> Writer.uint8(:composer_image_count, length(model.composer_images))
        |> encode_composer_images(model.composer_images)
      else
        writer
      end

    Writer.finish(writer)
  end

  @spec encode_composer_images(Writer.t(), [{pos_integer(), String.t()}]) :: Writer.t()
  defp encode_composer_images(writer, images) do
    Enum.reduce(images, writer, fn {id, name}, writer ->
      writer
      |> Writer.uint64(:composer_image_id, id)
      |> Writer.string8(:composer_image_name, name)
    end)
  end

  @spec encode_section(Section.t(), Writer.t()) :: Writer.t()
  defp encode_section(%Section{} = section, %Writer{} = writer) do
    writer =
      writer
      |> Writer.uint8(:section_id, Map.fetch!(@section_ids, section.id))
      |> Writer.string8(:section_title, section.title)
      |> Writer.string16(:section_empty, section.empty)
      |> Writer.uint16(:section_active_count, section.active_count)
      |> Writer.uint8(:section_item_count, Enum.count(section.items))

    Enum.reduce(section.items, writer, &encode_item/2)
  end

  @spec encode_item(Item.t(), Writer.t()) :: Writer.t()
  defp encode_item(%Item{} = item, %Writer{} = writer) do
    writer
    |> Writer.uint8(:item_kind, Map.fetch!(@item_kinds, item.kind))
    |> Writer.string8(:item_id, item.id)
    |> Writer.string16(:item_label, item.label)
    |> Writer.string16(:item_detail, item.detail)
    |> Writer.string16(:item_meta, item.meta)
    |> Writer.string8(:item_jump_key, item.jump_key || "")
    |> Writer.string8(:item_chord, item.chord)
    |> Writer.string8(:item_icon, item.icon)
    |> Writer.uint32(:item_icon_color, item.icon_color)
    |> Writer.uint8(:item_icon_kind, Map.fetch!(@icon_kinds, item.icon_kind))
    |> Writer.uint8(:item_state, item_state_byte(item))
    |> Writer.uint8(:item_group, Map.fetch!(@group_ids, item.group))
    |> Writer.uint8(:item_flags, item_flags(item))
    |> Writer.uint16(:item_needs_you_count, item.needs_you_count)
    |> Writer.uint16(:item_working_count, item.working_count)
    |> Writer.string8(:item_branch, item.branch)
    |> Writer.uint32(:item_changed_count, item.changed_count)
    |> Writer.uint16(:item_open_files_count, item.open_files_count)
    |> Writer.string8(:item_git_status, item.git_status)
    |> Writer.string8(:item_line_hint, item.line_hint)
    |> Writer.string16(:item_dir_path, item.dir_path)
    |> Writer.string16(:item_filename, item.filename)
    |> Writer.uint16(:item_error_count, item.error_count)
    |> Writer.string8(:item_recency_label, item.recency_label)
    |> Writer.string8(:item_target_label, item.target_label)
    |> Writer.string16(:item_snippet, item.snippet)
  end

  @spec item_state_byte(Item.t()) :: 0 | 1 | 2 | 3
  defp item_state_byte(%Item{live_state: state}) when state != :none do
    Map.fetch!(@state_ids, state)
  end

  defp item_state_byte(%Item{state: state}) when state in [:needs_you, :working, :done] do
    Map.fetch!(@state_ids, state)
  end

  defp item_state_byte(%Item{}), do: 0

  @spec item_flags(Item.t()) :: non_neg_integer()
  defp item_flags(%Item{} = item) do
    0
    |> set_bit(item.unsaved_recovery?, 0x01)
    |> set_bit(item.pinned?, 0x02)
    |> set_bit(item.minga_edit?, 0x04)
    |> set_bit(item.is_scratch?, 0x08)
  end

  @spec set_bit(non_neg_integer(), boolean(), non_neg_integer()) :: non_neg_integer()
  defp set_bit(acc, true, bit), do: bor(acc, bit)
  defp set_bit(acc, false, _bit), do: acc

  @spec bool_byte(boolean()) :: 0 | 1
  defp bool_byte(true), do: 1
  defp bool_byte(false), do: 0
end
