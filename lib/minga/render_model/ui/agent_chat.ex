defmodule Minga.RenderModel.UI.AgentChat do
  @moduledoc """
  Semantic agent chat model.

  Describes the agent conversation view: visibility, runtime status, the active
  model name and thinking level, the prompt buffer plus its cell-grid metadata
  (cursor, vim mode, line counts), an optional prompt completion popup, and the resident conversation messages with their stable BEAM-assigned IDs.
  Agent Help has its own semantic model and transport, so it remains available while chat is hidden.
  This is pure data with domain fields and **core types only**. It does not
  reference any product module; the editor builder pre-resolves every agent
  struct into the core views defined here before putting them on the model. The
  GUI adapters split the model across two commands:
  `Minga.Frontend.Adapter.GUI.AgentChatEncoder` owns `gui_agent_chat` (`0x78`)
  chrome encoding and chrome fingerprinting,
  `Minga.Frontend.Adapter.GUI.AgentTranscriptEncoder` owns
  `gui_agent_transcript` (`0x86`) resident framing, and
  `Minga.Frontend.Adapter.GUI.AgentChatMessageCodec` owns each transcript
  message body. A hidden panel is just `%AgentChat{visible?: false}`; the chrome
  encoder derives its change-detection fingerprint with `:erlang.phash2/1`, so
  no sentinel is needed.

  ## Messages

  `resident_messages` is a list of `{id, body}` tuples where `id` is a stable
  uint32 the GUI uses as a persistent identity. `body` is one of the resolved
  core message forms produced by the editor builder:

    * `{:user, text}` / `{:user, text, attachments}`
    * `{:user, text, attachments, :sent_now}`: a message Minga read after a step of the running turn, drawn inside that reply
    * `{:assistant, text}`
    * `{:styled_assistant, styled_lines}`
    * `{:assistant_markdown, markdown_blocks}`
    * `{:thinking, text, collapsed?, duration_ms}`
    * `{:tool_call, %AgentChat.ToolCallView{}}`
    * `{:styled_tool_call, %AgentChat.ToolCallView{}, styled_lines}`
    * `{:approval_tool_call, %AgentChat.ApprovalView{}}`
    * `{:system, text, level}`
    * `{:usage, %AgentChat.Usage{}}`

  Bare body tuples (without an `id` wrapper) are also accepted and encode with
  ID `0`, matching the historical wire behaviour.

  ## Composer hints

  `composer_hints` are the keys the focused composer answers to, in the order the composer's border shows them. The editor builder takes them from `Minga.Keymap.Scope.Agent.composer_key_hints/2`, so they always name a bound key; frontends render them exactly as sent and show them only while the composer has focus.

  ## Model pill

  `model_pill` is the label of the prompt box's one model control, authored by the editor builder: the model's short name and the thinking level it runs at, as "Sonnet 5 · Low". Frontends draw it exactly as sent; its tooltip names the provider and the full model from `model_name`, and the context from `context_usage`.

  ## Working folder

  `working_folder` carries the persistent working-folder and remote-host attribution for the open chat's composer badge, authored by the editor builder. It reflects the chat's own confirmed BEAM-owned working folder (never the window's active project or sidebar filter) and keeps showing the old confirmed folder while a move is pending or fails. `nil` omits section `0x1C` (hidden chat or ephemeral preview).

  ## Lifecycle notice

  A chat without a live conversation shows a notice. `lifecycle_headline` names what happened to the tab and `draft_note` tells the user the draft survives and which key starts a new session. Both are authored by the editor builder; frontends render them exactly as sent, and an empty `draft_note` means no note line. Neither is sent for a live conversation.

  ## Resident transcript

  `resident_messages` rides the dedicated `gui_agent_transcript` (0x86) stream
  so the frontend can scroll from local data (#2654). The editor builder applies
  `:agent_transcript_resident_max_bytes` as a contiguous most-recent suffix and
  sets `resident_truncated?` when it omits older complete messages. The adapter
  serializes that already-selected model exactly. `transcript_epoch` is an opaque change token that flips on structural change
  (session switch, display-start/compaction), driving the resident stream's
  full-replace-vs-append decision. Both default empty/zero so hidden or
  non-transcript surfaces produce no resident frame.
  """

  alias __MODULE__.ApprovalView
  alias __MODULE__.MarkdownBlock
  alias __MODULE__.PromptCompletion
  alias __MODULE__.StartRemedy
  alias __MODULE__.ToolCallView
  alias __MODULE__.Usage

  @typedoc "A styled text run: {text, fg_rgb, bg_rgb, flags} or with a trailing url."
  @type styled_run ::
          {String.t(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
          | {String.t(), non_neg_integer(), non_neg_integer(), non_neg_integer(), String.t()}

  @typedoc "A line of styled runs."
  @type styled_line :: [styled_run()]

  @typedoc "One image attachment span carried by a sent transcript message or queued row."
  @type message_image :: %{
          start_byte: non_neg_integer(),
          end_byte: non_neg_integer(),
          label: String.t(),
          filename: String.t(),
          media_type: String.t(),
          byte_size: non_neg_integer(),
          sha256: String.t(),
          available?: boolean()
        }

  @typedoc "A conversation message body."
  @type message_body ::
          {:user, String.t()}
          | {:user, String.t(), term()}
          | {:user, String.t(), term(), :sent_now}
          | {:assistant, String.t()}
          | {:styled_assistant, [styled_line()]}
          | {:assistant_markdown, [MarkdownBlock.t()]}
          | {:thinking, String.t(), boolean(), non_neg_integer() | nil}
          | {:tool_call, ToolCallView.t()}
          | {:styled_tool_call, ToolCallView.t(), [styled_line()]}
          | {:approval_tool_call, ApprovalView.t()}
          | {:system, String.t(), atom()}
          | {:usage, Usage.t()}

  @typedoc "One composer key hint: the keys as shown (`⌥↩`, `SPC a s`) and what they do."
  @type composer_hint :: {keys :: String.t(), action :: String.t()}

  @typedoc "A thinking level the model in use offers, as `{level, label}`: the level's id and the name the menu shows."
  @type thinking_option :: {level :: String.t(), label :: String.t()}

  @typedoc "One captured draft text snapshot shown in the desktop composer with its filename and Remove action."
  @type draft_attachment_item :: %{
          row_id: pos_integer(),
          kind: :selection | :buffer | :file | :diagnostics,
          label: String.t(),
          byte_size: non_neg_integer()
        }

  @typedoc "A reply's one footer, from the active approval or completed turn."
  @type reply_footer :: {:waiting, String.t()} | {:changed, String.t(), String.t()}

  @typedoc "Native presentation facts for a single transcript entry."
  @type turn_presentation :: %{
          timestamp: String.t() | nil,
          occurred_at_unix_ms: non_neg_integer() | nil,
          footer: reply_footer() | nil,
          turn_number: pos_integer() | nil
        }

  @typedoc "A message with its stable identity and optional presentation facts, or a bare body."
  @type message ::
          {pos_integer(), message_body()}
          | {pos_integer(), message_body(), turn_presentation()}
          | message_body()

  @typedoc """
  How full the conversation's context is, as `{label, detail}`, both authored by the BEAM.

  `label` is the short form the chat shows ("62k / 200k context · 31%"); a leading "~" marks a
  total with no provider-reported part. `detail` separates the provider-reported tokens from the
  estimated ones. Nil before the conversation has any context.
  """
  @type context_usage :: {String.t(), String.t()}

  @typedoc """
  The conversation pane's one-row window label (ADR-0009).

  Beside another window the conversation's pane carries the same label row a file pane does, and the label is `:focused` while the conversation is the focused window. `nil` when the conversation fills the window, which then has no header.
  """
  @type pane_label :: :focused | :unfocused | nil

  @typedoc "Target window identity `{window_id, accessibility_generation}` for focusing a split conversation pane."
  @type pane_target :: {pos_integer(), non_neg_integer()} | nil

  @typedoc "Kind of working folder reported for a chat session (section 0x1C)."
  @type working_folder_kind :: :unavailable | :scratch | :project | :folder

  @typedoc "Remote connection status reported for a chat session (section 0x1C)."
  @type remote_connection_status ::
          :local | :connected | :reconnecting | :disconnected | :ended | :unavailable

  @typedoc """
  Persistent working-folder and remote-host attribution for the open chat's composer badge.

  `label` is BEAM-authored display text (`"Scratch"`, `"Project · minga"`, `"Folder · notes"`). `path` holds the full folder path for pointer hover, keyboard inspection, and screen readers. `detail` carries the isolated-folder explanation for Scratch chats or the refusal reason when unavailable. `can_move?` controls whether the badge offers **Move chat to project…** via `agent_move_to_project`. `remote_host` is `""` for local chats, and `remote_status` is `:local` when local.
  """
  @type working_folder :: %{
          kind: working_folder_kind(),
          label: String.t(),
          path: String.t(),
          detail: String.t(),
          can_move?: boolean(),
          remote_host: String.t(),
          remote_status: remote_connection_status()
        }

  @typedoc """
  Availability of the Agent pane, independent of turn execution.

  A failed pane carries one plain sentence about the cause and the action that can fix it, or nil when no action applies.
  """
  @type lifecycle ::
          :conversation
          | :starting
          | {:failed, String.t(), StartRemedy.t() | nil}
          | {:disconnected, String.t(), String.t()}
          | :unavailable

  @typedoc "One-shot transcript scroll command carried in `transcript_focus`."
  @type scroll_cmd :: :none | :page_down | :page_up | :bottom | :top

  @typedoc """
  BEAM-owned keyboard focus target in the conversation transcript plus one-shot rail toggle and scroll signals.

  `focused_entry_id == 0` means no transcript item holds focus; `focused_block_index == -1` selects the whole entry or rail, and `>= 0` selects that 0-based fenced code block inside an assistant reply.
  """
  @type transcript_focus :: %{
          focused_entry_id: non_neg_integer(),
          focused_block_index: integer(),
          rail_toggle_entry_id: non_neg_integer(),
          rail_toggle_gen: non_neg_integer(),
          scroll_cmd: scroll_cmd(),
          scroll_gen: non_neg_integer()
        }

  @typedoc """
  Secret-free active model route, credential profile, capabilities, context pressure
  high-water mark, and Session Details shortcut hint (section 0x1F).
  """
  @type model_routing :: %{
          route_label: String.t(),
          credential_profile: String.t(),
          capabilities_label: String.t(),
          context_pressure_percent: non_neg_integer() | nil,
          context_pressure_high?: boolean(),
          session_details_hint: String.t()
        }

  @type t :: %__MODULE__{
          visible?: boolean(),
          title: String.t() | nil,
          working_folder: working_folder() | nil,
          pane_label: pane_label(),
          pane_target: pane_target(),
          session_started_at_unix_ms: non_neg_integer() | nil,
          reply_review_key: String.t() | nil,
          context_usage: context_usage() | nil,
          model_routing: model_routing() | nil,
          lifecycle: lifecycle(),
          lifecycle_headline: String.t(),
          draft_note: String.t(),
          status: atom(),
          # Chrome fields are typed `| nil` defensively: defstruct defaults are non-nil
          # and the builder always populates them, but the encoder retains `|| default`
          # fallbacks for directly-constructed structs (tests do this), so the types
          # reflect what the encoder actually tolerates rather than builder guarantees.
          model_name: String.t() | nil,
          model_pill: String.t(),
          thinking_level: String.t() | nil,
          thinking_options: [thinking_option()],
          pending_model_change: String.t() | nil,
          prompt: String.t() | nil,
          prompt_line_count: non_neg_integer() | nil,
          prompt_cursor_line: non_neg_integer() | nil,
          prompt_cursor_col: non_neg_integer() | nil,
          prompt_vim_mode: atom() | nil,
          prompt_visible_rows: non_neg_integer() | nil,
          prompt_presentation: pos_integer() | nil,
          draft_attachment_count: non_neg_integer(),
          draft_attachment_offer: pos_integer() | nil,
          draft_attachment_items: [draft_attachment_item()],
          pending_question: Minga.RenderModel.UI.QuestionCard.t() | nil,
          stop_target: {String.t(), String.t()} | nil,
          stop_key_hint: String.t() | nil,
          stopping?: boolean(),
          transcript_focus: transcript_focus() | nil,
          continue_target: {String.t(), String.t()} | nil,
          send_error_recovery: Minga.RenderModel.UI.AgentChat.SendErrorRecovery.t() | nil,
          queue_target: {String.t(), String.t(), pos_integer()} | nil,
          prompt_completion: PromptCompletion.t() | nil,
          input_focused: boolean(),
          composer_hints: [composer_hint()],
          resident_messages: [message()],
          message_images: [{pos_integer(), [message_image()]}],
          resident_truncated?: boolean(),
          resident_version: term(),
          transcript_epoch: non_neg_integer()
        }

  defstruct visible?: false,
            title: nil,
            working_folder: nil,
            pane_label: nil,
            pane_target: nil,
            session_started_at_unix_ms: nil,
            reply_review_key: nil,
            context_usage: nil,
            model_routing: nil,
            lifecycle: :conversation,
            lifecycle_headline: "",
            draft_note: "",
            status: :idle,
            model_name: "",
            model_pill: "",
            thinking_level: "",
            thinking_options: [],
            pending_model_change: nil,
            prompt: "",
            draft_attachment_count: 0,
            draft_attachment_offer: nil,
            draft_attachment_items: [],
            queue_target: nil,
            pending_question: nil,
            stop_target: nil,
            stop_key_hint: nil,
            stopping?: false,
            transcript_focus: nil,
            continue_target: nil,
            send_error_recovery: nil,
            prompt_line_count: 1,
            prompt_cursor_line: 0,
            prompt_cursor_col: 0,
            prompt_vim_mode: nil,
            prompt_visible_rows: 1,
            prompt_presentation: nil,
            prompt_completion: nil,
            input_focused: false,
            composer_hints: [],
            resident_messages: [],
            message_images: [],
            resident_truncated?: false,
            resident_version: nil,
            transcript_epoch: 0

  @doc "Selects a contiguous newest resident suffix without shortening any message."
  @spec resident_suffix([message()], pos_integer(), (message() -> pos_integer())) ::
          {[message()], boolean()}
  def resident_suffix(messages, max_bytes, entry_size)
      when is_list(messages) and is_function(entry_size, 1) do
    select_resident_suffix(Enum.reverse(messages), max_bytes, entry_size, [], 0)
  end

  @spec select_resident_suffix(
          [message()],
          pos_integer(),
          (message() -> pos_integer()),
          [message()],
          non_neg_integer()
        ) :: {[message()], boolean()}
  defp select_resident_suffix([], _max_bytes, _entry_size, selected, _selected_bytes),
    do: {selected, false}

  defp select_resident_suffix([newest | older], max_bytes, entry_size, [], _selected_bytes) do
    select_resident_suffix(older, max_bytes, entry_size, [newest], entry_size.(newest))
  end

  defp select_resident_suffix([message | older], max_bytes, entry_size, selected, selected_bytes) do
    message_bytes = entry_size.(message)

    select_resident_suffix_if_fits(
      message,
      older,
      max_bytes,
      entry_size,
      selected,
      selected_bytes,
      message_bytes
    )
  end

  @spec select_resident_suffix_if_fits(
          message(),
          [message()],
          pos_integer(),
          (message() -> pos_integer()),
          [message()],
          non_neg_integer(),
          pos_integer()
        ) :: {[message()], boolean()}
  defp select_resident_suffix_if_fits(
         message,
         older,
         max_bytes,
         entry_size,
         selected,
         selected_bytes,
         message_bytes
       )
       when selected_bytes + message_bytes <= max_bytes do
    select_resident_suffix(
      older,
      max_bytes,
      entry_size,
      [message | selected],
      selected_bytes + message_bytes
    )
  end

  defp select_resident_suffix_if_fits(
         _message,
         _older,
         _max_bytes,
         _entry_size,
         selected,
         _selected_bytes,
         _message_bytes
       ),
       do: {selected, true}

  defmodule PromptCompletion do
    @moduledoc """
    Prompt completion popup state for @-mention or /slash completion.

    `candidates` is the visible window of at most `max_rows/0` rows around the selection; the editor keeps the full candidate list. `selected` indexes into this window.

    `note` is one quiet line under the rows, empty for none: "+N more" when matches were left out, or "Type to search files" when a bare `@` has nothing likely to offer.
    """

    defmodule Candidate do
      @moduledoc """
      One completion row: `id` is what accepting the row inserts and what a click sends back, `name` leads the row, and `detail` follows it in the secondary colour. `tag` is a quiet word on the right: why a file ranked (`open`, `edited` or `M`), or `current` on the thinking level in use; empty for none.

      A file mention's `name` is the file name and its `detail` the project-relative directory (empty at the project root); a folder's `name` ends in `/`. A slash command's `name` has no slash and its `detail` is its one-line description.

      `group` is the heading the row sits under, such as "Conversation" for a command or "Thinking · Claude Sonnet 5" for a thinking level, empty for none. Rows of one group are sent next to each other. `matches` are the grapheme indices of `name` that the typed letters matched, ascending, for highlighting.
      """

      @enforce_keys [:id, :name]
      defstruct id: "", name: "", detail: "", tag: "", group: "", matches: []

      @type t :: %__MODULE__{
              id: String.t(),
              name: String.t(),
              detail: String.t(),
              tag: String.t(),
              group: String.t(),
              matches: [non_neg_integer()]
            }
    end

    @max_rows 8

    @type t :: %__MODULE__{
            type: :mention | :slash,
            candidates: [Candidate.t()],
            selected: non_neg_integer(),
            # nil-tolerated by the GUI encoder's `anchor_line || 0` fallback.
            anchor_line: non_neg_integer() | nil,
            anchor_col: non_neg_integer() | nil,
            note: String.t()
          }

    defstruct type: :mention,
              note: "",
              candidates: [],
              selected: 0,
              anchor_line: 0,
              anchor_col: 0

    @doc "The most rows the popup shows at once, on every frontend."
    @spec max_rows() :: pos_integer()
    def max_rows, do: @max_rows
  end

  defmodule ToolCallView do
    @moduledoc """
    Pre-resolved core view of a tool call message.

    The editor builder converts the agent's tool-call struct into this core view
    so the GUI encoder never touches the agent struct: `summary` is already the
    resolved one-line summary string, `status` is the `ToolStep` lifecycle status,
    and `auto_approved_scope` is a core atom (`:session | :turn | nil`).

    `step` is the one sentence the conversation shows for the call and `state` the shared state it is drawn in, both from `Minga.RenderModel.UI.AgentChat.ToolStep`, so no frontend maps a status to words.
    """

    @typedoc "Resolved tool-call state, including waiting to start and an explicitly expired approval."
    @type status :: Minga.RenderModel.UI.AgentChat.ToolStep.status()

    @typedoc "Resolved scope that auto-approved this tool call."
    @type auto_approved_scope :: :session | :turn | nil

    @typedoc "Resolved preview kind for inline tool-call previews."
    @type preview_kind :: :diff | :command | :target | :args

    @type t :: %__MODULE__{
            name: String.t(),
            summary: String.t(),
            result: String.t(),
            status: status(),
            is_error: boolean(),
            collapsed: boolean(),
            duration_ms: non_neg_integer() | nil,
            started_at_unix_ms: non_neg_integer() | nil,
            stop_key: String.t() | nil,
            diff_counts: {non_neg_integer(), non_neg_integer()} | nil,
            auto_approved_scope: auto_approved_scope(),
            preview_kind: preview_kind(),
            preview_lines: [String.t()],
            retained_output_offer: <<_::128>> | nil,
            source_link: {offer :: <<_::128>>, label :: String.t()} | nil,
            folder_recovery: {offer :: <<_::128>>, label :: String.t(), hint :: String.t()} | nil,
            step: String.t(),
            state: Minga.RenderModel.UI.AgentChat.ToolStep.state()
          }

    defstruct name: "",
              step: "",
              state: :working,
              summary: "",
              result: "",
              status: :running,
              is_error: false,
              collapsed: true,
              duration_ms: nil,
              started_at_unix_ms: nil,
              stop_key: nil,
              diff_counts: nil,
              auto_approved_scope: nil,
              preview_kind: :args,
              preview_lines: [],
              folder_recovery: nil,
              source_link: nil,
              retained_output_offer: nil
  end

  defmodule ApprovalView do
    @moduledoc """
    Pre-resolved core view of an inline approval tool call card.

    The editor builder runs the agent's approval-preview builder (or reads a
    supplied preview), then stores the already-built `preview_kind`
    (`:diff | :command | :target | :args`) and `preview_lines` here. The GUI
    encoder serializes these resolved fields without touching any agent struct.

    `summary` is the card's headline: the question it asks, in the decision's own words ("Write notes.txt?", "Run `mix test`?"), from `Minga.RenderModel.UI.AgentChat.ToolStep.question/2`. Frontends draw it as the card's title and never show `name`, the tool's raw name, to the user.

    `access_lines` say what the call needs beyond the sandbox's defaults ("Network access", "Write ~/Downloads", "Runs without the sandbox: ..."), with the model's reason as a "Why: ..." line. `rule_text` is the trust rule a rule decision grants ("`gh pr view` with network"), empty when the card offers none. `actions` are the card's controls in order, each with the key that answers it, its decision and its words. Frontends draw all three exactly as sent and never derive an action, a key, the access or the rule.

    `key_hint` is `nil` when the actions' keys answer the card right now. While the composer has focus the keys type into the draft instead, so `key_hint` is the `{keys, action}` hint that says how to leave it ("esc esc", "answer with keys"), from `Minga.Keymap.Scope.Agent.approval_key_hint/1`. Frontends then draw the actions without their keys and show the hint, and draw `[key] label` again once it is `nil`.
    """

    @typedoc "Resolved preview kind for an approval card."
    @type preview_kind :: :diff | :command | :target | :args

    @typedoc "An approval decision a card action sends."
    @type decision ::
            :approve
            | :approve_session
            | :approve_turn
            | :approve_rule_session
            | :approve_rule_project
            | :reject

    @typedoc "One control on the card."
    @type action :: %{key: String.t(), decision: decision(), label: String.t()}

    @type t :: %__MODULE__{
            name: String.t(),
            tool_call_id: String.t(),
            session_id: String.t(),
            request_id: String.t(),
            summary: String.t(),
            filename: String.t() | nil,
            diff_counts: {non_neg_integer(), non_neg_integer()} | nil,
            preview_kind: preview_kind(),
            preview_lines: [String.t()],
            access_lines: [String.t()],
            rule_text: String.t(),
            actions: [action()],
            key_hint: {keys :: String.t(), action :: String.t()} | nil
          }

    @enforce_keys [:tool_call_id, :session_id, :request_id]
    defstruct name: "",
              tool_call_id: "",
              session_id: nil,
              request_id: nil,
              summary: "",
              filename: nil,
              diff_counts: nil,
              preview_kind: :args,
              preview_lines: [],
              access_lines: [],
              rule_text: "",
              actions: [],
              key_hint: nil
  end

  defmodule Usage do
    @moduledoc """
    Pre-resolved core view of a turn-usage message.

    The editor builder copies the numeric fields and explicit provenance tags
    out of the agent's turn-usage struct into this core view so the GUI
    encoder serializes plain numbers and surfaces retain `:reported | :estimated | :unknown`.
    """

    @type provenance :: :reported | :estimated | :unknown

    @type t :: %__MODULE__{
            input: non_neg_integer(),
            output: non_neg_integer(),
            cache_read: non_neg_integer(),
            cache_write: non_neg_integer(),
            cost: float(),
            tokens_provenance: provenance(),
            cost_provenance: provenance()
          }

    defstruct input: 0,
              output: 0,
              cache_read: 0,
              cache_write: 0,
              cost: 0.0,
              tokens_provenance: :unknown,
              cost_provenance: :unknown
  end
end
