defmodule Minga.Test.ProtocolGolden.Messages.GuiActions do
  @moduledoc """
  Message golden fixtures for every `gui_action` kind, with every variant of each kind's tagged payload.

  Each fixture's bytes come from the action table in `docs/GUI_PROTOCOL.md`, checked against the clauses of `MingaEditor.Frontend.Protocol.GUI.decode_gui_action/2`, and the BEAM's real decoder must read them as the action the fixture states. Field names follow the docs table; where the table gives none, they follow the decoder's binary pattern.
  """

  import Minga.Test.ProtocolGolden.Wire

  alias MingaAgent.ToolApproval.Target, as: ApprovalTarget
  alias MingaEditor.Agent.FolderRecovery
  alias MingaEditor.Agent.RetainedOutputTarget
  alias MingaEditor.Agent.TranscriptSourceTarget
  alias MingaEditor.FileTree.DropIntent
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Target
  alias Minga.Test.ProtocolGolden.Messages

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>
  @multibyte "Café λ 日本語 🚀"
  @offer Base.decode16!("0102030405060708090A0B0C0D0E0F10")
  @max64 0xFFFF_FFFF_FFFF_FFFF

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    Enum.concat([
      simple(),
      files_and_git(),
      text_input(),
      search(),
      settings_and_system(),
      extensions(),
      pickers_and_targets(),
      agent(),
      drawers(),
      menus_and_review(),
      drops_and_objects()
    ])
  end

  defp a(action, case_name, body, term),
    do:
      Messages.gui_action(
        action,
        case_name,
        body,
        &Protocol.decode_event/1,
        {:ok, {:gui_action, term}}
      )

  defp empty, do: record([])

  defp simple do
    empty_actions =
      for name <-
            ~w(file_tree_collapse_all file_tree_refresh file_tree_edit_cancel system_will_sleep system_did_wake cmd_copy cmd_cut config_query search_next search_prev search_dismiss float_popup_dismiss chat_scrolled_away_from_bottom chat_returned_to_bottom)a do
        a(Atom.to_string(name), "empty", empty(), name)
      end

    empty_actions ++
      [
        a("toggle_panel", "typical", record(panel: u8(2)), {:toggle_panel, 2}),
        a("toggle_panel", "max", record(panel: u8(255)), {:toggle_panel, 255}),
        a(
          "agent_tool_toggle",
          "typical",
          record(message_id: u32(0xFFFF_FFFF)),
          {:agent_tool_toggle, 0xFFFF_FFFF}
        ),
        a(
          "chat_visible_anchor",
          "typical",
          record(epoch: u32(7), entry_id: u32(42), block_index: u32(3)),
          {:chat_visible_anchor, 7, 42, 3}
        ),
        a(
          "chat_visible_anchor",
          "whole_entry",
          record(epoch: u32(7), entry_id: u32(42), block_index: u32(0xFFFF_FFFF)),
          {:chat_visible_anchor, 7, 42, -1}
        ),
        a(
          "chat_visible_anchor",
          "clear",
          record(epoch: u32(7), entry_id: u32(0), block_index: u32(0xFFFF_FFFF)),
          {:chat_visible_anchor, 7, 0, -1}
        ),
        a(
          "execute_command",
          "typical",
          record(name: str16("buffer_next")),
          {:execute_command, "buffer_next"}
        ),
        a("execute_command", "empty", record(name: str16("")), {:execute_command, ""}),
        a(
          "execute_command",
          "multibyte_target",
          record(name: str16("copy_git_path:1:0:" <> @multibyte)),
          {:execute_command, "copy_git_path:1:0:" <> @multibyte}
        ),
        a(
          "scroll_to_line",
          "typical",
          record(window_id: u16(3), generation: u64(@max64), line: u32(0xFFFF_FFFF)),
          {:scroll_to_line, 3, @max64, 0xFFFF_FFFF}
        ),
        a(
          "scroll_to_visual_rank",
          "typical",
          record(window_id: u16(3), presentation_id: u64(9), rank: u32(120)),
          {:scroll_to_visual_rank, 3, 9, 120}
        ),
        a(
          "fold_toggle_at_line",
          "typical",
          record(window_id: u16(2), generation: u64(5), buffer_line: u32(40)),
          {:fold_toggle_at_line, 2, 5, 40}
        ),
        a(
          "focus_window",
          "typical",
          record(window_id: u16(0xFFFF), generation: u64(@max64)),
          {:focus_window, 0xFFFF, @max64}
        ),
        a(
          "pane_row_fit",
          "typical",
          record(window_id: u16(2), generation: u64(9), rows: u16(24)),
          {:pane_row_fit, 2, 9, 24}
        ),
        a(
          "empty_state_activate",
          "typical",
          record(item_id: str8("recent:lib/café.ex")),
          {:empty_state_activate, "recent:lib/café.ex"}
        ),
        a(
          "empty_state_activate",
          "empty",
          record(item_id: str8("")),
          {:empty_state_activate, ""}
        ),
        a("hover_focus", "typical", record(offer_id: u64(@max64)), {:hover_focus, @max64}),
        a(
          "picker_item_activate",
          "typical",
          record(activation_generation: u32(4), activation_id: u32(17)),
          {:picker_item_activate, 4, 17}
        ),
        a(
          "picker_fit",
          "typical",
          record(generation: u32(4), rows: u16(0xFFFF)),
          {:picker_fit, 4, 0xFFFF}
        ),
        a(
          "picker_query_changed",
          "typical",
          record(generation: u32(4), edit_seq: u32(9), query: str16(@multibyte)),
          {:picker_query_changed, 4, 9, @multibyte}
        ),
        a(
          "picker_query_changed",
          "empty_query",
          record(generation: u32(0), edit_seq: u32(0), query: str16("")),
          {:picker_query_changed, 0, 0, ""}
        )
      ]
  end

  defp git_path(action, section, path),
    do:
      a(
        action,
        "section_#{section}",
        record(panel_id: u64(7), path: str16(path), section: u8(section)),
        {String.to_atom(action), 7, path, section}
      )

  defp files_and_git do
    paths =
      for action <-
            ~w(git_stage_file git_unstage_file git_discard_file git_open_file git_open_diff),
          section <- 0..3,
          do: git_path(action, section, "lib/a:b/café.ex")

    panels =
      for action <-
            ~w(git_stage_all git_unstage_all git_push git_pull git_fetch git_pull_and_retry) do
        field = if action == "git_pull_and_retry", do: :toast_id, else: :panel_id
        a(action, "typical", record([{field, u64(@max64)}]), {String.to_atom(action), @max64})
      end

    [
      a(
        "open_file",
        "typical",
        record(path: str16("/src/lib/café.ex")),
        {:open_file, "/src/lib/café.ex"}
      ),
      a(
        "open_file",
        "invalid_utf8",
        record(path: str16(@invalid_utf8)),
        {:open_file, @invalid_utf8}
      ),
      a(
        "file_tree_edit_confirm",
        "typical",
        record(edit_token: u32(3), text: str16("new name λ.ex")),
        {:file_tree_edit_confirm, 3, "new name λ.ex"}
      ),
      a(
        "file_tree_edit_confirm",
        "empty_text",
        record(edit_token: u32(0xFFFF_FFFF), text: str16("")),
        {:file_tree_edit_confirm, 0xFFFF_FFFF, ""}
      ),
      a(
        "git_commit",
        "commit",
        record(panel_id: u64(7), amend: u8(0), msg: str16("fix: λ\n\nbody")),
        {:git_commit, 7, "fix: λ\n\nbody", false}
      ),
      a(
        "git_commit",
        "amend",
        record(panel_id: u64(7), amend: u8(1), msg: str16("")),
        {:git_commit, 7, "", true}
      ),
      a(
        "git_commit_amend",
        "typical",
        record(panel_id: u64(7), msg: str16("amended")),
        {:git_commit, 7, "amended", true}
      )
    ] ++ paths ++ panels
  end

  defp text_input do
    gestures =
      for {phase, name} <- [
            {0, :begin},
            {1, :tap},
            {2, :repeat_initial},
            {3, :repeat_next},
            {5, :cancel}
          ] do
        a(
          "space_leader_gesture",
          Atom.to_string(name),
          record(phase: u8(phase)),
          {:space_leader_gesture, name}
        )
      end

    gestures ++
      [
        a(
          "space_leader_gesture",
          "chord",
          record(phase: u8(4), codepoint: u32(?f), modifiers: u8(0x0F)),
          {:space_leader_gesture, {:chord, ?f, 0x0F}}
        ),
        a(
          "text_commit",
          "ordered",
          record(origin: u8(0), text: str16(@multibyte)),
          {:text_commit, :ordered, @multibyte}
        ),
        a(
          "text_commit",
          "ordered_empty",
          record(origin: u8(0), text: str16("")),
          {:text_commit, :ordered, ""}
        ),
        a(
          "text_commit",
          "document_composition",
          record(
            origin: u8(1),
            window_id: u16(3),
            presentation_id: u64(@max64),
            text: str16("日本")
          ),
          {:text_commit, {:document, 3, @max64}, "日本"}
        ),
        a(
          "which_key_press",
          "typical",
          record(path: str16("SPC f"), codepoint: u32(?f), modifiers: u8(0)),
          {:which_key_press, "SPC f", ?f, 0}
        ),
        a("which_key_back", "typical", record(path: str16("SPC")), {:which_key_back, "SPC"}),
        a("which_key_back", "root", record(path: str16("")), {:which_key_back, ""})
      ]
  end

  defp search do
    [
      a(
        "find_pasteboard_search",
        "forward",
        record(direction: u8(0), text: str16("needle λ")),
        {:find_pasteboard_search, "needle λ", 0}
      ),
      a(
        "find_pasteboard_search",
        "backward",
        record(direction: u8(1), text: str16("")),
        {:find_pasteboard_search, "", 1}
      ),
      a(
        "search_query",
        "typical",
        record(session_id: u32(2), edit_seq: u32(5), query: str16("fo+ λ"), flags: u8(0x07)),
        {:search_query, 2, 5, "fo+ λ", 0x07}
      ),
      a("search_focus", "find", record(replace_mode: u8(0)), {:search_focus, false}),
      a("search_focus", "replace", record(replace_mode: u8(1)), {:search_focus, true}),
      a(
        "search_replace",
        "typical",
        record(replacement: str16("bar λ")),
        {:search_replace, "bar λ"}
      ),
      a("search_replace_all", "empty", record(replacement: str16("")), {:search_replace_all, ""})
    ]
  end

  defp config(key, tag, value_node, value),
    do:
      a(
        "config_update",
        "#{key}_#{tag}",
        record(key: str8(key), type_tag: u8(tag), value: value_node),
        {:config_update, String.to_existing_atom(key), value}
      )

  defp settings_and_system do
    thermal =
      for {byte, state} <- [
            {0, :nominal},
            {1, :fair},
            {2, :serious},
            {3, :critical},
            {255, {:unknown, 255}}
          ] do
        label = if is_atom(state), do: Atom.to_string(state), else: "unknown"

        a(
          "power_thermal_state",
          label,
          record(low_power: u8(if(byte == 3, do: 1, else: 0)), thermal_state: u8(byte)),
          {:power_thermal_state, byte == 3, state}
        )
      end

    fonts =
      for {byte, name} <- [{0, :decrease}, {1, :increase}, {2, :reset}] do
        a(
          "font_size_adjust",
          Atom.to_string(name),
          record(adjustment: u8(byte)),
          {:font_size_adjust, name}
        )
      end

    [
      config("wrap", 1, u8(1), true),
      config("cursorline", 1, u8(0), false),
      config("tab_width", 2, i32(-1), -1),
      config("font_family", 3, str16("JetBrains Mono λ"), "JetBrains Mono λ"),
      config("line_numbers", 4, str16("relative"), :relative),
      config("font_size", 5, f64(13.5), 13.5),
      a(
        "notification_dismiss",
        "typical",
        record(id: str16("n-1")),
        {:notification_dismiss, "n-1"}
      ),
      a(
        "notification_action",
        "typical",
        record(id: str16("n-1"), action_id: str16("retry λ")),
        {:notification_action, "n-1", "retry λ"}
      ),
      a(
        "observatory_inspect",
        "typical",
        record(pid: str16("<0.123.0>")),
        {:observatory_inspect, "<0.123.0>"}
      ),
      a(
        "system_will_unmount",
        "typical",
        record(path: str16("/Volumes/USB λ")),
        {:system_will_unmount, "/Volumes/USB λ"}
      )
    ] ++ thermal ++ fonts
  end

  defp extensions do
    [
      a(
        "extension_action",
        "with_payload",
        record(
          extension_id: str16("acme.tools"),
          action: str16("run"),
          extension_payload: fixed(<<0, 1, 2, 0xFF>>)
        ),
        {:extension_action, "acme.tools", "run", <<0, 1, 2, 0xFF>>}
      ),
      a(
        "extension_action",
        "empty_payload",
        record(
          extension_id: str16("acme"),
          action: str16("noop"),
          extension_payload: fixed(<<>>)
        ),
        {:extension_action, "acme", "noop", <<>>}
      ),
      a(
        "extension_panel_action",
        "index_context",
        record(
          extension: str8("acme"),
          action: str8("open"),
          context_kind: u8(1),
          index: u16(0xFFFF)
        ),
        {:extension_panel_action, "acme", "open", %{index: 0xFFFF}}
      ),
      a(
        "extension_panel_action",
        "node_context",
        record(
          extension: str8("acme"),
          action: str8("open"),
          context_kind: u8(2),
          node_id: str8("node-λ")
        ),
        {:extension_panel_action, "acme", "open", %{node_id: "node-λ"}}
      ),
      a(
        "extension_panel_action",
        "no_context",
        record(extension: str8("acme"), action: str8("refresh")),
        {:extension_panel_action, "acme", "refresh", %{}}
      )
    ]
  end

  @semantic [
    {1, :completion, [{1, :accept}]},
    {2, :picker, [{1, :activate_item}, {3, :dismiss}]},
    {3, :file_tree,
     [
       {1, :primary},
       {2, :toggle},
       {3, :open_in_split},
       {4, :delete},
       {5, :rename},
       {6, :duplicate},
       {7, :new_file},
       {8, :new_folder}
     ]},
    {4, :command_completion, [{1, :accept}]},
    {5, :timeline, [{1, :navigate}, {2, :review_file}]},
    {6, :review,
     [{1, :back_to_chat}, {2, :review_file}, {3, :keep_mine}, {4, :use_agent_version}]},
    {7, :agent_prompt_completion, [{1, :accept}]}
  ]

  defp pickers_and_targets do
    for {surface_byte, surface, intents} <- @semantic, {intent_byte, intent} <- intents do
      a(
        "semantic_item_activate",
        "#{surface}_#{intent}",
        record(
          surface: u8(surface_byte),
          intent: u8(intent_byte),
          generation: u32(6),
          item_id: str16("item:λ")
        ),
        %Target{surface: surface, intent: intent, generation: 6, item_id: "item:λ"}
      )
    end
  end

  defp approval(decision_byte, decision) do
    a(
      "agent_tool_approval",
      Atom.to_string(decision),
      record(
        session_id: str16("s-1"),
        request_id: str16("r-1"),
        tool_call_id: str16("call-λ"),
        decision: u8(decision_byte)
      ),
      {:agent_tool_approval, ApprovalTarget.new("s-1", "r-1", "call-λ"), decision}
    )
  end

  defp queue(label, action, row, removed, term) do
    {row_id, row_rev} = row
    {removed_id, removed_rev} = removed

    a(
      "agent_queue_action",
      label,
      record(
        action: u8(action),
        workspace_id: u32(4),
        record_id: str16("rec-1"),
        row_id: u64(row_id),
        row_revision: u64(row_rev),
        removed_id: u64(removed_id),
        removed_revision: u64(removed_rev)
      ),
      term
    )
  end

  defp peek(label, kind, window, displayed, target, position, intent) do
    {row, column} = position

    a(
      "subagent_peek_action",
      label,
      record(
        kind: u8(kind),
        window_id: u16(window),
        displayed: str16(displayed),
        target: str16(target),
        row: u32(row),
        column: u32(column)
      ),
      {:subagent_peek_action, intent, window, displayed, target, position}
    )
  end

  defp agent do
    decisions = [
      :approve,
      :approve_session,
      :approve_turn,
      :reject,
      :approve_rule_session,
      :approve_rule_project
    ]

    approvals =
      for {decision, byte} <- Enum.with_index(decisions, 1), do: approval(byte, decision)

    queues = [
      queue(
        "select",
        0,
        {5, 6},
        {0, 0},
        {:agent_queue_action, {4, "rec-1"}, :select, {5, 6}, nil}
      ),
      queue(
        "remove",
        1,
        {5, 6},
        {0, 0},
        {:agent_queue_action, {4, "rec-1"}, :remove, {5, 6}, nil}
      ),
      queue(
        "paste_after",
        2,
        {5, 6},
        {7, 8},
        {:agent_queue_action, {4, "rec-1"}, :paste_after, {5, 6}, {7, 8}}
      ),
      queue(
        "paste_before",
        3,
        {5, 6},
        {7, 8},
        {:agent_queue_action, {4, "rec-1"}, :paste_before, {5, 6}, {7, 8}}
      ),
      queue(
        "paste_after_nothing_waiting",
        2,
        {0, 0},
        {7, 8},
        {:agent_queue_action, {4, "rec-1"}, :paste_after, nil, {7, 8}}
      ),
      queue("edit", 4, {5, 6}, {0, 0}, {:agent_queue_action, {4, "rec-1"}, :edit, {5, 6}, nil}),
      queue("close", 5, {0, 0}, {0, 0}, {:agent_queue_action, {4, "rec-1"}, :close, nil, nil}),
      queue(
        "composer",
        6,
        {0, 0},
        {0, 0},
        {:agent_queue_action, {4, "rec-1"}, :composer, nil, nil}
      ),
      queue(
        "send_now",
        7,
        {5, 6},
        {0, 0},
        {:agent_queue_action, {4, "rec-1"}, :send_now, {5, 6}, nil}
      )
    ]

    peeks = [
      peek("started", 0, 3, "", "child-1", {0, 0}, :started),
      peek("sibling", 1, 4, "child-1", "child-2", {0, 0}, :sibling),
      peek("brief", 2, 4, "child-1", "", {0, 0}, :brief),
      peek("compose", 3, 4, "child-1", "", {2, 7}, :compose),
      peek("submit", 4, 4, "child-1", "", {0, 0}, :submit),
      peek("close", 5, 4, "child-1", "", {0, 0}, :close),
      peek("inspect", 6, 4, "child-1", "", {0, 0}, :inspect),
      peek("started_key", 7, 3, "12", "child-1", {0, 0}, :started_key),
      peek("insert_text", 8, 65_534, "42", "hello λ", {0, 0}, :insert_text)
    ]

    questions =
      for action <- 0..8 do
        a(
          "agent_question_action",
          "action_#{action}",
          record(offer: u64(@max64), step: u8(4), action: u8(action), index: u8(8)),
          {:agent_question_action, @max64, 4, action, 8}
        )
      end

    retained = fn action, field, term_fun ->
      a(
        action,
        "typical",
        record([{:message_id, u32(9)}, {field, fixed(@offer)}]),
        term_fun.(@offer, 9)
      )
    end

    [
      a(
        "agent_prompt_fit",
        "typical",
        record(window_id: u16(65_534), generation: u64(3), columns: u16(80), max_rows: u16(12)),
        {:agent_prompt_fit, 65_534, 3, 80, 12}
      ),
      a(
        "agent_prompt_scroll",
        "down",
        record(window_id: u16(65_534), generation: u64(3), delta_rows: i32(4)),
        {:agent_prompt_scroll, 65_534, 3, 4}
      ),
      a(
        "agent_prompt_scroll",
        "up_min",
        record(window_id: u16(65_534), generation: u64(@max64), delta_rows: i32(-2_147_483_648)),
        {:agent_prompt_scroll, 65_534, @max64, -2_147_483_648}
      ),
      a(
        "agent_composer_submit",
        "with_offer",
        record(prompt_generation: u64(3), attachment_offer: u64(@max64)),
        {:agent_composer_submit, 3, @max64}
      ),
      a(
        "agent_composer_submit",
        "no_offer",
        record(prompt_generation: u64(3), attachment_offer: u64(0)),
        {:agent_composer_submit, 3, nil}
      ),
      a(
        "agent_composer_queue",
        "steering",
        record(
          prompt_generation: u64(3),
          attachment_offer: u64(0),
          kind: u8(0),
          session_id: str16("s-1"),
          request_id: str16("r-1"),
          sequence: u64(1)
        ),
        {:agent_composer_queue, 3, nil, :steering, {"s-1", "r-1", 1}}
      ),
      a(
        "agent_composer_queue",
        "follow_up",
        record(
          prompt_generation: u64(3),
          attachment_offer: u64(5),
          kind: u8(1),
          session_id: str16("s-1"),
          request_id: str16("r-1"),
          sequence: u64(@max64)
        ),
        {:agent_composer_queue, 3, 5, :follow_up, {"s-1", "r-1", @max64}}
      ),
      a(
        "agent_stop_turn",
        "typical",
        record(session_id: str16("s-1"), request_id: str16("r-λ")),
        {:agent_stop_turn, {"s-1", "r-λ"}}
      ),
      a(
        "agent_continue_turn",
        "typical",
        record(session_id: str16("s-1"), request_id: str16("r-0")),
        {:agent_continue_turn, {"s-1", "r-0"}}
      ),
      a("agent_start_remedy", "retry", record(remedy: u8(1)), {:agent_start_remedy, :retry}),
      a(
        "agent_start_remedy",
        "set_up_provider",
        record(remedy: u8(2)),
        {:agent_start_remedy, :set_up_provider}
      ),
      a(
        "agent_notification_open",
        "typical",
        record(identity: fixed(@offer)),
        {:agent_notification_open, @offer}
      ),
      retained.(
        "agent_read_retained_output",
        :retained_output_offer,
        &{:agent_read_retained_output, RetainedOutputTarget.new(&1, &2)}
      ),
      retained.(
        "agent_open_transcript_source",
        :source_offer,
        &{:agent_open_transcript_source, TranscriptSourceTarget.new(&1, &2)}
      ),
      retained.(
        "agent_folder_recovery",
        :folder_recovery_offer,
        &{:agent_folder_recovery, FolderRecovery.new(&1, &2)}
      )
    ] ++ approvals ++ queues ++ peeks ++ questions
  end

  defp output(label, payload, term),
    do:
      a(
        "output_drawer_action",
        label,
        record([offer: u64(9), stream_instance: u32(2)] ++ payload),
        {:output_drawer_action, 9, 2, term}
      )

  defp drawers do
    tasks = [
      a(
        "tasks_drawer_action",
        "click",
        record(flags: u8(0), offer: u64(5), row_id: str8("task-1"), action: str8("select")),
        {:tasks_drawer_action, {:click, "task-1", "select"}, {5, false}}
      ),
      a(
        "tasks_drawer_action",
        "click_visible_empty_row",
        record(flags: u8(2), offer: u64(5), row_id: str8(""), action: str8("empty:agent_new")),
        {:tasks_drawer_action, {:click, "", "empty:agent_new"}, {5, true}}
      ),
      a(
        "tasks_drawer_action",
        "key",
        record(flags: u8(1), offer: u64(5), codepoint: u32(?y), modifiers: u8(0)),
        {:tasks_drawer_action, {:key, ?y, 0}, {5, false}}
      ),
      a(
        "tasks_drawer_action",
        "key_visible",
        record(flags: u8(3), offer: u64(5), codepoint: u32(13), modifiers: u8(2)),
        {:tasks_drawer_action, {:key, 13, 2}, {5, true}}
      )
    ]

    outputs = [
      output("close", [kind: u8(0)], :close),
      output("visit", [kind: u8(1), row_id: u32(7)], {:visit, 7}),
      output("toggle_level", [kind: u8(2), index: u8(3)], {:toggle_level, 3}),
      output("toggle_subsystem", [kind: u8(3), index: u8(7)], {:toggle_subsystem, 7}),
      output("set_query", [kind: u8(4), query: str16("error λ")], {:query, "error λ"}),
      output("reset_filters", [kind: u8(5)], :reset_filters),
      output(
        "scroll_away",
        [kind: u8(6), row_id: u32(7), scroll_seq: u32(2)],
        {:scrolled_away, 7, 2}
      ),
      output("follow_latest", [kind: u8(7)], :latest),
      output("resize", [kind: u8(8), height_percent: u8(60)], {:resize, 60}),
      output("select", [kind: u8(9), row_id: u32(0xFFFF_FFFF)], {:select, 0xFFFF_FFFF}),
      output("open_query", [kind: u8(10)], :open_query),
      output("open_levels", [kind: u8(11)], :open_levels),
      output("open_subsystems", [kind: u8(12)], :open_subsystems),
      output(
        "observe_viewport",
        [kind: u8(13), row_id: u32(7), resume_generation: u32(0)],
        {:viewport, 7, 0}
      )
    ]

    tasks ++
      outputs ++
      install_output() ++
      surface_actions() ++
      surface_action_payloads() ++
      home_and_new_project_actions() ++
      onboarding_actions()
  end

  # From docs/GUI_PROTOCOL.md (0x8B..0x93), which land before the BEAM decodes them (#6093).
  defp home_and_new_project_actions do
    doc = fn action, case_name, body, term ->
      Messages.documented_gui_action(
        action,
        case_name,
        body,
        &Protocol.decode_event/1,
        {:ok, {:gui_action, term}}
      )
    end

    [
      doc.(
        "empty_state_composer_focus",
        "blur",
        record(focused: u8(0)),
        {:empty_state_composer_focus, false}
      ),
      doc.(
        "empty_state_composer_focus",
        "focus",
        record(focused: u8(1)),
        {:empty_state_composer_focus, true}
      ),
      doc.(
        "empty_state_composer_change",
        "typical",
        record(text: str16("Plan refactor λ")),
        {:empty_state_composer_change, "Plan refactor λ"}
      ),
      doc.(
        "empty_state_composer_change",
        "empty",
        record(text: str16("")),
        {:empty_state_composer_change, ""}
      ),
      doc.("empty_state_composer_submit", "empty", empty(), :empty_state_composer_submit),
      doc.(
        "empty_state_composer_insert_newline",
        "empty",
        empty(),
        :empty_state_composer_insert_newline
      ),
      doc.("empty_state_pick_model", "empty", empty(), :empty_state_pick_model),
      doc.("empty_state_review", "empty", empty(), :empty_state_review),
      doc.(
        "new_project_modal_change",
        "typical",
        record(path_text: str16("~/code/pulse-cli")),
        {:new_project_modal_change, "~/code/pulse-cli"}
      ),
      doc.(
        "new_project_modal_change",
        "empty",
        record(path_text: str16("")),
        {:new_project_modal_change, ""}
      ),
      doc.("new_project_modal_submit", "empty", empty(), :new_project_modal_submit),
      doc.("new_project_modal_cancel", "empty", empty(), :new_project_modal_cancel)
    ]
  end

  # From docs/GUI_PROTOCOL.md (0x94..0xA1), which land before the BEAM decodes them (#6085).
  defp onboarding_actions do
    doc = fn action, case_name, body, term ->
      Messages.documented_gui_action(
        action,
        case_name,
        body,
        &Protocol.decode_event/1,
        {:ok, {:gui_action, term}}
      )
    end

    [
      doc.(
        "onboarding_select_step",
        "keys",
        record(step_id: str8("keys")),
        {:onboarding_select_step, "keys"}
      ),
      doc.(
        "onboarding_select_step",
        "appearance",
        record(step_id: str8("appearance")),
        {:onboarding_select_step, "appearance"}
      ),
      doc.("onboarding_next", "empty", empty(), :onboarding_next),
      doc.("onboarding_back", "empty", empty(), :onboarding_back),
      doc.("onboarding_finish", "empty", empty(), :onboarding_finish),
      doc.("onboarding_skip", "empty", empty(), :onboarding_skip),
      doc.("onboarding_cancel", "empty", empty(), :onboarding_cancel),
      doc.(
        "onboarding_set_editing_model",
        "vim",
        record(editing_model: u8(0)),
        {:onboarding_set_editing_model, :vim}
      ),
      doc.(
        "onboarding_set_editing_model",
        "cua",
        record(editing_model: u8(1)),
        {:onboarding_set_editing_model, :cua}
      ),
      doc.(
        "onboarding_set_theme",
        "typical",
        record(theme_id: str16("catppuccin_latte")),
        {:onboarding_set_theme, "catppuccin_latte"}
      ),
      doc.(
        "onboarding_set_font_family",
        "typical",
        record(font_family: str16("JetBrains Mono")),
        {:onboarding_set_font_family, "JetBrains Mono"}
      ),
      doc.(
        "onboarding_set_font_family",
        "custom",
        record(font_family: str16("")),
        {:onboarding_set_font_family, ""}
      ),
      doc.(
        "onboarding_custom_font_focus",
        "blur",
        record(focused: u8(0)),
        {:onboarding_custom_font_focus, false}
      ),
      doc.(
        "onboarding_custom_font_focus",
        "focus",
        record(focused: u8(1)),
        {:onboarding_custom_font_focus, true}
      ),
      doc.(
        "onboarding_custom_font_change",
        "typical",
        record(text: str16("Input Mono")),
        {:onboarding_custom_font_change, "Input Mono"}
      ),
      doc.(
        "onboarding_custom_font_change",
        "empty",
        record(text: str16("")),
        {:onboarding_custom_font_change, ""}
      ),
      doc.(
        "onboarding_set_font_size",
        "typical",
        record(font_size: u8(14)),
        {:onboarding_set_font_size, 14}
      ),
      doc.(
        "onboarding_set_font_size",
        "min",
        record(font_size: u8(6)),
        {:onboarding_set_font_size, 6}
      ),
      doc.(
        "onboarding_set_font_size",
        "max",
        record(font_size: u8(72)),
        {:onboarding_set_font_size, 72}
      ),
      doc.(
        "onboarding_set_font_ligatures",
        "off",
        record(enabled: u8(0)),
        {:onboarding_set_font_ligatures, false}
      ),
      doc.(
        "onboarding_set_font_ligatures",
        "on",
        record(enabled: u8(1)),
        {:onboarding_set_font_ligatures, true}
      ),
      doc.(
        "onboarding_copy_config_preview",
        "empty",
        empty(),
        :onboarding_copy_config_preview
      ),
      doc.(
        "onboarding_set_available_fonts",
        "typical",
        record(families: str16("JetBrains Mono\nSF Mono\nDejaVu Sans Mono")),
        {:onboarding_set_available_fonts, ["JetBrains Mono", "SF Mono", "DejaVu Sans Mono"]}
      ),
      doc.(
        "onboarding_set_available_fonts",
        "empty",
        record(families: str16("")),
        {:onboarding_set_available_fonts, []}
      ),
      doc.(
        "onboarding_toggle_ai_plugin",
        "add",
        record(plugin_id: str8("claude_bridge"), selected: u8(1)),
        {:onboarding_toggle_ai_plugin, "claude_bridge", true}
      ),
      doc.(
        "onboarding_toggle_ai_plugin",
        "remove",
        record(plugin_id: str8("minga_antigravity"), selected: u8(0)),
        {:onboarding_toggle_ai_plugin, "minga_antigravity", false}
      ),
      doc.(
        "onboarding_set_apple_intelligence",
        "off",
        record(selected: u8(0)),
        {:onboarding_set_apple_intelligence, false}
      ),
      doc.(
        "onboarding_set_apple_intelligence",
        "on",
        record(selected: u8(1)),
        {:onboarding_set_apple_intelligence, true}
      ),
      doc.("onboarding_oauth_start", "empty", empty(), :onboarding_oauth_start),
      doc.("onboarding_oauth_cancel", "empty", empty(), :onboarding_oauth_cancel),
      doc.("onboarding_oauth_sign_out", "empty", empty(), :onboarding_oauth_sign_out),
      doc.(
        "onboarding_api_key_save",
        "typical",
        record(provider_id: str8("anthropic"), api_key: str16("demo-placeholder-key")),
        {:onboarding_api_key_save, "anthropic", "demo-placeholder-key"}
      ),
      doc.(
        "onboarding_api_key_delete",
        "typical",
        record(provider_id: str8("anthropic")),
        {:onboarding_api_key_delete, "anthropic"}
      ),
      doc.(
        "onboarding_gateway_toggle",
        "collapse",
        record(expanded: u8(0)),
        {:onboarding_gateway_toggle, false}
      ),
      doc.(
        "onboarding_gateway_toggle",
        "expand",
        record(expanded: u8(1)),
        {:onboarding_gateway_toggle, true}
      ),
      doc.(
        "onboarding_gateway_update",
        "set_name",
        record(kind: u8(0), name: str16("acme")),
        {:onboarding_gateway_update, {:set_name, "acme"}}
      ),
      doc.(
        "onboarding_gateway_update",
        "set_base_url",
        record(kind: u8(1), base_url: str16("https://llm.acme.internal/v1")),
        {:onboarding_gateway_update, {:set_base_url, "https://llm.acme.internal/v1"}}
      ),
      doc.(
        "onboarding_gateway_update",
        "set_token",
        record(kind: u8(2), token: str16("demo-bearer-token")),
        {:onboarding_gateway_update, {:set_token, "demo-bearer-token"}}
      ),
      doc.(
        "onboarding_gateway_update",
        "clear_token",
        record(kind: u8(2), token: str16("")),
        {:onboarding_gateway_update, {:set_token, ""}}
      ),
      doc.(
        "onboarding_gateway_update",
        "toggle_model",
        record(kind: u8(3), model_id: str16("llama-3.3-70b"), selected: u8(1)),
        {:onboarding_gateway_update, {:toggle_model, "llama-3.3-70b", true}}
      ),
      doc.(
        "onboarding_gateway_update",
        "upsert_manual_model",
        record(
          kind: u8(4),
          model_id: str16("acme-coder-32b"),
          tools: u8(1),
          context_window: u32(131_072),
          max_output: u32(16_384)
        ),
        {:onboarding_gateway_update,
         {:upsert_manual_model, "acme-coder-32b", true, 131_072, 16_384}}
      ),
      doc.(
        "onboarding_gateway_update",
        "remove_manual_model",
        record(kind: u8(5), model_id: str16("acme-coder-32b")),
        {:onboarding_gateway_update, {:remove_manual_model, "acme-coder-32b"}}
      ),
      doc.("onboarding_gateway_verify", "empty", empty(), :onboarding_gateway_verify),
      doc.(
        "onboarding_gateway_discard_draft",
        "empty",
        empty(),
        :onboarding_gateway_discard_draft
      ),
      doc.(
        "onboarding_ai_input_focus",
        "blur",
        record(focused: u8(0)),
        {:onboarding_ai_input_focus, false}
      ),
      doc.(
        "onboarding_ai_input_focus",
        "focus",
        record(focused: u8(1)),
        {:onboarding_ai_input_focus, true}
      ),
      doc.("onboarding_retry_failed", "empty", empty(), :onboarding_retry_failed),
      doc.("onboarding_open_home", "empty", empty(), :onboarding_open_home)
    ]
  end

  # From docs/GUI_PROTOCOL.md (0x89), which lands before the BEAM decodes the kind (#6045, #6046).
  defp surface_actions do
    for {label, surface_id, offer, action_id, row_id} <- [
          {"close", 0, 9, "close", 0},
          {"visit", 0, 9, "visit", 42},
          {"remedy", 0, 9, "lsp_restart", 0},
          {"quickfix_visit_limits", 1, @max64, "visit", @max64},
          {"onboarding_set_mcp_server", 194, 1, "set_mcp_server", 2},
          {"onboarding_remote_host_focus", 194, 1, "remote_host_focus", 1},
          {"onboarding_remote_host_add", 194, 1, "remote_host_add", 0},
          {"onboarding_set_install_cli", 194, 1, "set_install_cli", 1},
          {"onboarding_set_agent_approval", 194, 1, "set_agent_approval", 2},
          {"onboarding_set_sandbox_enabled", 194, 1, "set_sandbox_enabled", 1},
          {"onboarding_set_extension_source", 194, 1, "set_extension_source", 1}
        ] do
      Messages.documented_gui_action(
        "surface_action",
        label,
        record(
          surface_id: u8(surface_id),
          offer: u64(offer),
          action_id: str8(action_id),
          row_id: u64(row_id)
        ),
        &Protocol.decode_event/1,
        {:ok, {:gui_action, {:surface_action, surface_id, offer, action_id, row_id}}}
      )
    end
  end

  # From docs/GUI_PROTOCOL.md (0x8A), which lands before the BEAM decodes the kind (#6054, #6056, #6057).
  defp surface_action_payloads do
    for {label, surface_id, offer, action_id, row_id, aux_id, payload} <- [
          {"output_set_query", 2, 9, "set_query", 0, 0, "error λ"},
          {"output_scroll_away", 2, 9, "scroll_away", 42, 5, ""},
          {"git_commit", 6, @max64, "commit", 0, 0, "fix: λ\n\nbody"},
          {"onboarding_set_font_family_seq", 194, 1, "set_font_family", 0, 7, "JetBrains Mono"},
          {"onboarding_toggle_mcp_harness", 194, 1, "toggle_mcp_harness", 0, 0, "claude_code"},
          {"onboarding_remote_host_change", 194, 1, "remote_host_change", 0, 0, "dev@box:2222"},
          {"onboarding_remote_host_remove", 194, 1, "remote_host_remove", 0, 0, "dev@box:22"},
          {"onboarding_toggle_extension", 194, 1, "toggle_extension", 0, 0, "git_extended"}
        ] do
      Messages.documented_gui_action(
        "surface_action_payload",
        label,
        record(
          surface_id: u8(surface_id),
          offer: u64(offer),
          action_id: str8(action_id),
          row_id: u64(row_id),
          aux_id: u64(aux_id),
          payload: str16(payload)
        ),
        &Protocol.decode_event/1,
        {:ok,
         {:gui_action,
          {:surface_action_payload, surface_id, offer, action_id, row_id, aux_id, payload}}}
      )
    end
  end

  # From docs/GUI_PROTOCOL.md (0x87), which lands before the BEAM decodes the kind (#5792).
  defp install_output do
    for {label, offer, kind, line, term} <- [
          {"close", 7, 0, 0, :close},
          {"retry", 7, 1, 0, :retry},
          {"select", 7, 2, 4, {:select, 4}},
          {"select_limits", @max64, 2, 0xFFFF_FFFF, {:select, 0xFFFF_FFFF}}
        ] do
      Messages.documented_gui_action(
        "install_output_drawer_action",
        label,
        record(offer: u64(offer), kind: u8(kind), line: u32(line)),
        &Protocol.decode_event/1,
        {:ok, {:gui_action, {:install_output_drawer_action, offer, term}}}
      )
    end
  end

  defp menus_and_review do
    hover =
      for {label, id, term} <- [
            {"open", 0, :open},
            {"actions", 1, :actions},
            {"link", 2, {:link, 2}},
            {"focus", 65_533, :focus},
            {"copy", 65_534, :copy},
            {"close", 65_535, :close}
          ] do
        a(
          "hover_open_action",
          label,
          record(offer_id: u64(4), action_id: u16(id)),
          {:hover_open_action, 4, term}
        )
      end

    reviews =
      for {kind, cmd} <- [
            {1, :task_review_keep},
            {2, :task_review_reject},
            {3, :task_review_keep_all},
            {5, :task_review_diff}
          ] do
        a(
          "task_review_action",
          Atom.to_string(cmd),
          record(window_id: u16(2), generation: u64(3), offer: u64(4), kind: u8(kind)),
          {:task_review_action, 2, 3, 4, {:decision, cmd}}
        )
      end

    hover ++
      reviews ++
      [
        a(
          "task_review_action",
          "press_field",
          record(
            window_id: u16(2),
            generation: u64(3),
            offer: u64(4),
            kind: u8(0),
            line: u32(10),
            field_index: u16(1)
          ),
          {:task_review_action, 2, 3, 4, {:press, 10, 1}}
        ),
        a(
          "task_review_action",
          "fit",
          record(
            window_id: u16(2),
            generation: u64(3),
            offer: u64(0),
            kind: u8(4),
            columns: u16(80),
            rows: u16(30)
          ),
          {:task_review_action, 2, 3, 0, {:fit, 80, 30}}
        ),
        a(
          "act_menu_action",
          "pointer",
          record(offer_id: u64(9), action_id: u16(0xFFFF)),
          {:act_menu_action, 9, 0xFFFF}
        ),
        a(
          "act_menu_action",
          "pointer_bound",
          record(offer_id: u64(9), action_id: u16(0), target_visible: u8(1)),
          {:act_menu_action, 9, 0, true}
        ),
        a(
          "act_menu_action",
          "key",
          record(
            offer_id: u64(9),
            codepoint: u32(0x10FFFF),
            modifiers: u8(4),
            target_visible: u8(0)
          ),
          {:act_menu_key, 9, 0x10FFFF, 4, false}
        ),
        a(
          "act_menu_action",
          "filter_text",
          record(offer_id: u64(9), text_marker: u8(0xFF), text: str32("ren λ")),
          {:act_menu_filter_text, 9, "ren λ"}
        ),
        a(
          "act_menu_target",
          "picker",
          record(kind: u8(0), generation: u32(4), activation_id: u32(17)),
          {:act_menu_target, {:picker, 4, 17}}
        ),
        a(
          "act_menu_target",
          "fold",
          record(kind: u8(1), window_id: u16(2), generation: u64(3), source_line: u32(40)),
          {:act_menu_target, {:fold, 2, 3, 40}}
        ),
        a(
          "act_menu_target",
          "file_tree",
          record(kind: u8(2), generation: u64(3), item_id: str16("lib/a.ex")),
          {:act_menu_target, {:file_tree, 3, "lib/a.ex"}}
        ),
        a(
          "act_menu_target",
          "approval",
          record(
            kind: u8(3),
            session_id: str16("s-1"),
            request_id: str16("r-1"),
            tool_call_id: str16("c-1")
          ),
          {:act_menu_target, {:approval, ApprovalTarget.new("s-1", "r-1", "c-1")}}
        ),
        a(
          "act_menu_target",
          "tasks_row",
          record(kind: u8(4), row_id: str16("task-1"), approval_offer: u64(0)),
          {:act_menu_target, {:task, "task-1", 0}}
        ),
        a(
          "review_ribbon_act",
          "text",
          record(
            window_id: u16(2),
            gutter_revision: u64(3),
            kind: u8(0),
            unit: u64(4),
            source_line: u32(10),
            byte_column: u32(5),
            screen_row: u16(6),
            screen_column: u16(7)
          ),
          {:review_ribbon_act, 2, 3, {:text, 4, {10, 5}}, {6, 7}}
        ),
        a(
          "review_ribbon_act",
          "deletion",
          record(
            window_id: u16(2),
            gutter_revision: u64(3),
            kind: u8(1),
            unit: u64(4),
            source_line: u32(0),
            byte_column: u32(0),
            screen_row: u16(0),
            screen_column: u16(0)
          ),
          {:review_ribbon_act, 2, 3, {:gap, 4, {0, 0}}, {0, 0}}
        )
      ]
  end

  defp position_fields,
    do: [
      window_id: u16(3),
      presentation_id: u64(9),
      row_index: u32(10),
      row_id: u64(11),
      utf16_offset: u32(12)
    ]

  defp position_term,
    do: %{window_id: 3, presentation_id: 9, row_index: 10, row_id: 11, utf16_offset: 12}

  defp drops_and_objects do
    drop_paths = ["/tmp/a λ.png", "/tmp/b.txt"]

    objects =
      for {byte, name} <- [{0, :open}, {1, :remove}, {2, :menu}] do
        a(
          "inline_object_action",
          Atom.to_string(name),
          record(object_id: u32(7), action: u8(byte)),
          {:inline_object_action, 7, name}
        )
      end

    objects ++
      [
        a(
          "inline_object_action",
          "move",
          record([object_id: u32(7), action: u8(3)] ++ position_fields()),
          {:inline_object_action, 7, {:move, position_term()}}
        ),
        a(
          "drop_files",
          "text_position",
          record(
            [drop_id: u32(1), target: u8(0)] ++
              position_fields() ++ [paths: list(16, Enum.map(drop_paths, &str16/1))]
          ),
          {:drop_files, 1, {:text, position_term()}, drop_paths}
        ),
        a(
          "drop_files",
          "transcript",
          record(drop_id: u32(0xFFFF_FFFF), target: u8(1), paths: list(16, [str16("/x")])),
          {:drop_files, 0xFFFF_FFFF, :transcript, ["/x"]}
        ),
        a(
          "file_dialog_result",
          "cancel",
          record(request_id: u32(4), outcome: u8(0), paths: list(16, [])),
          {:file_dialog_result, 4, :cancel}
        ),
        a(
          "file_dialog_result",
          "open",
          record(
            request_id: u32(4),
            outcome: u8(1),
            paths: list(16, Enum.map(drop_paths, &str16/1))
          ),
          {:file_dialog_result, 4, {:open, drop_paths}}
        ),
        a(
          "file_dialog_result",
          "save_as",
          record(request_id: u32(4), outcome: u8(2), paths: list(16, [str16("/out λ.txt")])),
          {:file_dialog_result, 4, {:save_as, "/out λ.txt"}}
        ),
        a(
          "file_tree_drop",
          "into_directory",
          record(
            target_index: u16(3),
            target_path_hash: u32(0xDEAD_BEEF),
            target_kind: u8(1),
            modifiers: u8(0x04),
            target_id: str16("dir:lib"),
            target_path: str16("/src/lib"),
            sources: list(16, [str16("/src/a.ex"), str16("/src/λ.ex")]),
            generation: u32(8)
          ),
          {:file_tree_drop,
           DropIntent.new(
             source_paths: ["/src/a.ex", "/src/λ.ex"],
             target_index: 3,
             target_id: "dir:lib",
             generation: 8,
             target_path_hash: 0xDEAD_BEEF,
             target_path: "/src/lib",
             target_dir?: true,
             modifiers: 0x04
           )}
        ),
        a(
          "file_tree_drop",
          "onto_file_no_sources",
          record(
            target_index: u16(0),
            target_path_hash: u32(0),
            target_kind: u8(0),
            modifiers: u8(0),
            target_id: str16(""),
            target_path: str16(""),
            sources: list(16, []),
            generation: u32(0)
          ),
          {:file_tree_drop,
           DropIntent.new(
             source_paths: [],
             target_index: 0,
             target_id: "",
             generation: 0,
             target_path_hash: 0,
             target_path: "",
             target_dir?: false,
             modifiers: 0
           )}
        )
      ]
  end
end
