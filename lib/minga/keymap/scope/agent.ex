defmodule Minga.Keymap.Scope.Agent do
  @moduledoc """
  Keymap scope for the conversation transcript and composer.

  Provides vim-like navigation, fold/collapse, copy, search, and panel
  management bindings. In normal mode, keys like `j`/`k` scroll the chat,
  `y`/`Y` copy content, and prefix sequences (`z`, `g`, `]`, `[`) provide
  fold, go-to, and bracket navigation.

  The composer is a buffer with Vim editing. It starts in Insert, where printable characters type. By default (`:chat_enter_sends` on) the keys follow Claude Code: `↩` (and its macOS alias `⌘↩`) sends from Insert and Normal, and queues the draft for after the turn while Minga works; `⌃↩` (or `⌃X ⌃S` from any terminal) in Insert sends now, steering a working turn; `⌥↩` adds a new line in Insert. With `:chat_enter_sends` off, `↩` in Insert adds a new line, `⌥↩` queues, and Normal-mode `↩` or `⌘↩` sends, steering while Minga works, as #4055 built it. `⌘.` stops Minga. Ctrl+C and ESC return to Normal mode; Ctrl+C also stops a working turn.

  The keymap context carries the setting as `:chat_enter_sends` (see `MingaEditor.Input.AgentPanel.keymap_context/1`); a context without it gets the default.

  All bindings are declared as trie data and resolved through the scope
  system. Context-dependent behavior (e.g., `y` copies a code block normally
  but accepts a diff hunk during review) is handled by guards on command
  functions, not separate dispatch paths.
  """

  use Minga.Keymap.Scope.Builder,
    name: :agent,
    display_name: "Agent"

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.CUADefaults
  alias Minga.Keymap.Defaults

  import Minga.Keymap.Sigil

  # Modifier bitmasks
  @ctrl 0x02
  @alt 0x04
  @cmd 0x08

  # Special codepoints
  @enter 13

  # Non-Super CUA stop chord for Linux and terminals (avoids Ctrl+. Act Menu and Ctrl+C copy).
  @cua_stop_key {?., @alt}
  @cua_stop_hint "⌥."

  @doc "The non-Super CUA stop key tuple (`Alt+.`) used on Linux and terminals."
  @spec cua_stop_key() :: Bindings.key()
  def cua_stop_key, do: @cua_stop_key

  @doc "The display label (`⌥.`) for the non-Super CUA stop chord."
  @spec cua_stop_hint() :: String.t()
  def cua_stop_hint, do: @cua_stop_hint

  # What leaving the composer lets you do while an approval waits.
  @approval_hint_action "answer with keys"

  # Group specs for each vim state.
  @insert_groups [:ctrl_agent_common, :newline_variants]
  @input_normal_groups [:ctrl_agent_common]
  @cua_groups [
    :newline_variants,
    :cua_desktop_chords,
    {:cua_navigation, exclude: [:half_page_up, :half_page_down]}
  ]

  # ── Behaviour callbacks ────────────────────────────────────────────────────

  @impl true
  @spec keymap(Minga.Keymap.Scope.vim_state(), Minga.Keymap.Scope.context()) ::
          Bindings.node_t()
  def keymap(:normal, context) do
    if Keyword.get(context, :disconnected_chat),
      do: disconnected_trie(),
      else: merge_trie(normal_trie(), start_remedy_keymap(:chat, context))
  end

  def keymap(:insert, context), do: insert_trie(enter_sends?(context))

  def keymap(:input_normal, context),
    do:
      merge_trie(
        input_normal_trie(enter_sends?(context)),
        start_remedy_keymap(:composer, context)
      )

  def keymap(:cua, context) do
    if Keyword.get(context, :disconnected_chat),
      do: disconnected_trie(),
      else: merge_trie(cua_trie(), start_remedy_keymap(:cua, context))
  end

  def keymap(_state, _context), do: Bindings.new()

  # There is no composer on this surface. AgentNav still owns transcript
  # movement and consumes unbound text rather than editing the file behind it.
  defp disconnected_trie do
    Bindings.new()
    |> Bindings.bind(~k(c), :connect_saved_conversation, "Remote conversation")
    |> Bindings.bind(~k(q), :agent_close, "Return to editor")
    |> Bindings.bind(~k(ESC), :agent_dismiss_or_noop, "Dismiss/cancel")
    |> Bindings.bind(~k(g g), :agent_nav_top, "Go to top")
  end

  @typedoc "The remedy a failed Agent start offers, passed as the `:agent_start_remedy` context."
  @type start_remedy :: :retry | :set_up_provider

  @typedoc """
  Where keys go: Vim chat navigation, the Vim composer in Normal (`:composer`) or Insert (`:composer_insert`), or the CUA Agent view, which has one trie for chat and composer.
  """
  @type start_remedy_focus :: :chat | :composer | :composer_insert | :cua

  # One table names, for each focus, the key that runs a failed start's remedy,
  # the command it runs and the hint frontends show. Enter goes through prompt
  # submit, which runs the remedy unless the draft is a known slash command. In
  # the composer's Insert, Enter adds a newline, so the hint names Escape first
  # and Insert binds nothing more. `r` in chat navigation has no draft to protect
  # and runs the remedy itself.
  @start_remedy_keys %{
    chat: {"r", :agent_start_remedy, "r"},
    composer: {"RET", :agent_submit_or_newline, "Enter"},
    composer_insert: {nil, nil, "Esc, Enter"},
    cua: {"RET", :agent_submit_or_newline, "Enter"}
  }

  @doc """
  The key hint for running a failed start's remedy at the given focus: `r` in chat navigation, Enter in the composer.

  Both come from the same table as the bindings, so the hint names the key that works where focus is.
  """
  @spec start_remedy_key_hint(start_remedy_focus()) :: String.t()
  def start_remedy_key_hint(focus) do
    {_binding, _command, hint} = Map.fetch!(@start_remedy_keys, focus)
    hint
  end

  @doc """
  The remedy bindings at the given focus while the context offers a remedy, otherwise an empty trie.

  Chat navigation merges this into its `:normal` trie, so `r` runs the remedy and every other key, including `s` for the session switcher, keeps its meaning. The Vim composer merges it into its input-normal trie, so Enter runs the remedy from Normal; in Insert, Enter adds a newline and the trie is empty. CUA merges it into its single trie, so Enter submits from chat as well as from the composer. Prompt submit runs the remedy unless the draft is a known slash command.
  """
  @spec start_remedy_keymap(start_remedy_focus(), Minga.Keymap.Scope.context()) ::
          Bindings.node_t()
  def start_remedy_keymap(focus, context) do
    case {Keyword.get(context, :agent_start_remedy), Map.fetch!(@start_remedy_keys, focus)} do
      {remedy, {binding, command, _hint}}
      when remedy in [:retry, :set_up_provider] and is_binary(binding) ->
        Bindings.bind(
          Bindings.new(),
          Minga.Keymap.KeyParser.parse!(binding),
          remedy_command(focus, command, context),
          start_remedy_description(remedy)
        )

      _none ->
        Bindings.new()
    end
  end

  @doc """
  The leader sequence that starts a new local Agent session, read from the given leader trie, or nil when the editing model cannot reach it.

  Vim reaches the leader from chat navigation. CUA reaches it only through the SPC chord, so with `space_leader: :off` CUA has no key for it. A user who rebinds or unbinds `:agent_new_session` changes the hint with the binding.
  """
  @spec new_session_key_hint(Bindings.node_t(), :vim | :cua, :chord | :off) :: String.t() | nil
  def new_session_key_hint(_leader_trie, :cua, :off), do: nil

  def new_session_key_hint(leader_trie, _editing_model, _space_leader),
    do: leader_command_hint(leader_trie, :agent_new_session)

  @doc "Returns the current leader binding for reviewing agent changes, when reachable."
  @spec reply_review_key_hint(Bindings.node_t(), :vim | :cua, :chord | :off) :: String.t() | nil
  def reply_review_key_hint(_leader_trie, :cua, :off), do: nil

  def reply_review_key_hint(leader_trie, _editing_model, _space_leader),
    do: leader_command_hint(leader_trie, :task_review)

  @doc "Returns the current leader binding for inspecting session usage and details, when reachable."
  @spec session_details_key_hint(Bindings.node_t(), :vim | :cua, :chord | :off) ::
          String.t() | nil
  def session_details_key_hint(_leader_trie, :cua, :off), do: nil

  def session_details_key_hint(leader_trie, _editing_model, _space_leader),
    do: leader_command_hint(leader_trie, :agent_session_details)

  @spec leader_command_hint(Bindings.node_t(), atom()) :: String.t() | nil
  defp leader_command_hint(leader_trie, command) do
    case Bindings.sequences_for_command(leader_trie, command) do
      [keys | _longer] -> Bindings.format_sequence([Defaults.leader_key() | keys])
      [] -> nil
    end
  end

  @doc """
  Whether `↩` sends from the Vim composer's Insert mode under the given keymap context: the context's `:chat_enter_sends`, on when the context does not say.
  """
  @spec enter_sends?(Minga.Keymap.Scope.context()) :: boolean()
  def enter_sends?(context) when is_list(context),
    do: Keyword.get(context, :chat_enter_sends, true) != false

  @typedoc "Where the composer's keys go: Vim Insert, Vim Normal, another Vim mode (Visual, operator-pending, Replace), or the CUA composer."
  @type composer_focus :: :insert | :normal | :other_mode | :cua

  @typedoc """
  Facts that change the composer's hints: `:native_gui` (the macOS app can send ⌘), `:working` (this conversation has a turn to stop, including a turn waiting for approval), `:stopped` (the composer can continue the exact stopped turn without sending the draft), `:remedy` (a failed start binds ↩ in Normal to its remedy, which the chat shows with its own key, so nothing sends), `:busy` (the turn is thinking or running a tool and no stopped turn is offered to continue, so `↩` queues; `MingaEditor.State.Agent.composer_working?/1`), `:sends_queued` (the draft is empty and a message waits for the turn to end, so `↩` sends that message now), `:enter_sends` (the `:chat_enter_sends` setting, on when absent) and `:ctrl_enter` (the frontend can send ⌃↩ apart from ↩: the macOS app always, a terminal only with the Kitty keyboard protocol).
  """
  @type composer_hint_option ::
          {:native_gui, boolean()}
          | {:busy, boolean()}
          | {:sends_queued, boolean()}
          | {:enter_sends, boolean()}
          | {:ctrl_enter, boolean()}
          | {:working, boolean()}
          | {:stopped, boolean()}
          | {:remedy, boolean()}

  @doc """
  The key hints the focused composer shows, most important first, as `{keys, action}` pairs.

  Each hint names a key this scope binds for that focus (or, for stop in the terminal, the leader key `SPC a s`), so a hint never promises a key that does nothing. A terminal cannot send ⌘, so the terminal hints name the keys it can send.
  """
  @spec composer_key_hints(composer_focus(), [composer_hint_option()]) :: [
          {String.t(), String.t()}
        ]
  def composer_key_hints(focus, opts \\ [])

  def composer_key_hints(focus, opts) when is_list(opts) do
    if Keyword.get(opts, :remedy, false),
      do: remedy_key_hints(focus, Keyword.get(opts, :enter_sends, true)),
      else: send_key_hints(focus, opts)
  end

  @doc """
  The hint an approval card shows while the composer has focus, as a `{keys, action}` pair: the keys that leave the composer so the card's own keys answer it.

  The card's letter keys answer only once the composer has lost focus (`MingaEditor.Input.ToolApproval`), so a draft never turns into a decision. From Vim Insert, or another Vim mode such as Visual, `esc` returns to Normal and a second `esc` leaves the composer; from Normal, and in the CUA composer, one `esc` leaves it.

  `closers` counts what sits above the composer and closes on its own `esc` first, keeping the composer focused: an open @-mention or slash completion popup, and a picker or Insert completion that holds the keys. An overlay that brings its own editing mode, such as `:` command completion, is counted by `focus` instead. Each adds a leading `esc`.
  """
  @spec approval_key_hint(composer_focus(), non_neg_integer()) :: {String.t(), String.t()}
  def approval_key_hint(focus, closers \\ 0) when is_integer(closers) and closers >= 0 do
    leave = if focus in [:normal, :cua], do: 1, else: 2
    {Enum.map_join(1..(closers + leave), " ", fn _ -> "esc" end), @approval_hint_action}
  end

  # With Enter sending, ↩ in Insert runs the remedy as it does in Normal, and the chat shows that key.
  @spec remedy_key_hints(composer_focus(), boolean()) :: [{String.t(), String.t()}]
  defp remedy_key_hints(:insert, false), do: [{"↩", "new line"}, {"esc", "normal"}]
  defp remedy_key_hints(_focus, _enter_sends), do: []

  @spec send_key_hints(composer_focus(), [composer_hint_option()]) :: [{String.t(), String.t()}]
  defp send_key_hints(focus, opts) do
    native? = Keyword.get(opts, :native_gui, false)
    send = if Keyword.get(opts, :stopped, false), do: "continue", else: "send"
    stop = if Keyword.get(opts, :working, false), do: stop_hint(native?, focus), else: []

    # Stop comes first while a turn works: it is the key a user needs most then, and a narrow composer
    # drops hints from the end, so the first hint is the last one lost.
    enter_sends? = Keyword.get(opts, :enter_sends, true)
    enter = enter_hint(enter_sends?, send, opts)

    case focus do
      :insert -> stop ++ insert_hints(enter_sends?, native?, enter, opts)
      :normal -> stop ++ [enter, {"i", "insert"}]
      # Visual and the other Vim modes keep every key for the edit under way: nothing sends or stops there.
      :other_mode -> [{"esc", "normal"}]
      :cua -> stop ++ [enter | cua_send_now_hint(opts)] ++ [{"⌥↩", "new line"}]
    end
  end

  @spec insert_hints(boolean(), boolean(), {String.t(), String.t()}, [composer_hint_option()]) ::
          [{String.t(), String.t()}]
  defp insert_hints(true, _native?, enter, opts),
    do: [enter | steer_hint(opts)] ++ [{"⌥↩", "new line"}, {"esc", "normal"}]

  defp insert_hints(false, native?, {_keys, send}, _opts),
    do: [insert_send_hint(native?, send), {"⌥↩", "queue"}, {"esc", "normal"}]

  # ↩ queues while the turn is busy when it sends from Insert, and on an empty draft it sends the first queued message
  # now; otherwise it sends (or continues).
  @spec enter_hint(boolean(), String.t(), [composer_hint_option()]) :: {String.t(), String.t()}
  defp enter_hint(true, send, opts) do
    cond do
      not Keyword.get(opts, :busy, false) -> {"↩", send}
      Keyword.get(opts, :sends_queued, false) -> {"↩", "send queued now"}
      true -> {"↩", "queue"}
    end
  end

  defp enter_hint(false, send, _opts), do: {"↩", send}

  # ⌃↩ sends into a busy turn now. Without the Kitty keyboard protocol a terminal sends ⌃↩ as ↩, which queues, so there
  # the hint names ⌃X ⌃S, which every terminal sends.
  @spec steer_hint([composer_hint_option()]) :: [{String.t(), String.t()}]
  defp steer_hint(opts) do
    cond do
      not Keyword.get(opts, :busy, false) -> []
      Keyword.get(opts, :ctrl_enter, false) -> [{"⌃↩", "send now"}]
      true -> [{"⌃X ⌃S", "send now"}]
    end
  end

  # Desktop shortcuts bind ⌃↩ to send now but not ⌃X ⌃S, which cuts there, so a terminal without ⌃↩ hints none.
  @spec cua_send_now_hint([composer_hint_option()]) :: [{String.t(), String.t()}]
  defp cua_send_now_hint(opts) do
    if Keyword.get(opts, :busy, false) and Keyword.get(opts, :ctrl_enter, false),
      do: [{"⌃↩", "send now"}],
      else: []
  end

  @spec insert_send_hint(boolean(), String.t()) :: {String.t(), String.t()}
  defp insert_send_hint(true, send), do: {"⌘↩", send}
  defp insert_send_hint(false, send), do: {"esc ↩", send}

  # The terminal has no ⌘: Normal reaches the leader, Insert stops with ⌃C,
  # and CUA stops with ⌥. (non-Super, avoiding ⌃. Act Menu and ⌃C copy).
  @spec stop_hint(boolean(), composer_focus()) :: [{String.t(), String.t()}]
  defp stop_hint(true, _focus), do: [{"⌘.", "stop"}]
  defp stop_hint(false, :normal), do: [{"SPC a s", "stop"}]
  defp stop_hint(false, :insert), do: [{"⌃C", "stop"}]
  defp stop_hint(false, :cua), do: [{@cua_stop_hint, "stop"}]
  defp stop_hint(false, :other_mode), do: []

  # The composer's Normal-mode Enter keeps its own command, so the key has one meaning; with Enter sending from
  # Insert that command sends while nothing works, which runs the remedy.
  @spec remedy_command(start_remedy_focus(), atom(), Minga.Keymap.Scope.context()) :: atom()
  defp remedy_command(:composer, _command, context), do: send_command(enter_sends?(context))
  defp remedy_command(_focus, command, _context), do: command

  @spec start_remedy_description(start_remedy()) :: String.t()
  defp start_remedy_description(:retry), do: "Retry Agent start"
  defp start_remedy_description(:set_up_provider), do: "Set up provider"

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  @impl true
  @spec localleader_keymap(Minga.Keymap.Scope.context()) :: Bindings.node_t()
  def localleader_keymap(_context), do: localleader_trie()

  @spec localleader_trie() :: Bindings.node_t()
  defp localleader_trie do
    Bindings.new()
    |> Bindings.bind(~k(m), :agent_pick_model, "Pick model")
    |> Bindings.bind(~k(t), :agent_pick_thinking, "Pick thinking level")
    |> Bindings.bind(~k(r), :agent_session_rename, "Rename agent")
    |> Bindings.bind(~k(a), :agent_session_archive, "Archive or unarchive agent")
    |> Bindings.bind(~k(p), :agent_move_to_project, "Move to project")
    |> Bindings.bind(~k(k), :agent_checklist, "Inspect checklist")
    |> Bindings.bind(~k(q), :agent_queued_inputs, "Open queue")
    |> Bindings.bind(~k(h), :agent_retained_history, "Read retained messages")
    |> Bindings.bind(~k(l), :agent_start_session_picker, "Pick where it runs")
    |> Bindings.bind(~k(u), :agent_session_details, "Session usage & details")
    |> Bindings.bind(~k(x), :agent_stop_session, "Stop agent")
  end

  @impl true
  @spec help_groups(atom()) :: [Minga.Keymap.Scope.help_group()]
  def help_groups(:cua_linux), do: cua_linux_help()
  def help_groups(:cua_macos), do: cua_macos_help()
  def help_groups(_focus), do: chat_help()

  @impl true
  @spec included_groups() :: [atom() | {atom(), keyword()}]
  def included_groups do
    [
      :ctrl_agent_common,
      :newline_variants,
      :cua_desktop_chords,
      {:cua_navigation, exclude: [:half_page_up, :half_page_down]}
    ]
  end

  # ── Normal mode bindings ───────────────────────────────────────────────────

  @spec normal_trie() :: Bindings.node_t()
  defp normal_trie do
    Bindings.new()
    #
    # Navigation keys (j, k, G, Ctrl-D, Ctrl-U, etc.) are NOT bound here.
    # They pass through to AgentNav, which updates semantic transcript scroll state.
    #
    # Only DOMAIN-SPECIFIC commands live in this trie: collapse, copy,
    # focus, session, panel management.
    #
    # PREFIX RULE: every prefix key claimed by this trie (g, z, ], [)
    # must have ALL reasonable sub-bindings defined. Standard vim commands
    # map to their Mode FSM command atoms. Domain commands map to agent-
    # specific atoms. No sub-binding falls through, because the prefix
    # key was consumed by the trie and the Mode FSM never saw it.
    #
    # g-prefix: domain + vim standard commands
    |> Bindings.bind(~k(g g), :agent_nav_top, "Go to top")
    |> Bindings.bind(~k(g .), :act_menu, "Act on the current target")
    |> Bindings.bind(~k(g f), :agent_open_transcript_source, "Open source from completed step")
    |> Bindings.bind(~k(g o), :agent_open_retained_output, "View output from completed step")
    |> Bindings.bind(~k(g a), :agent_apply_code_block, "Compare proposed code")
    |> Bindings.bind(~k(g p), :agent_pin_message, "Pin/unpin message")
    |> Bindings.bind(~k(g d), :goto_definition, "Go to definition")
    |> Bindings.bind(~k(g b), :agent_provenance_return, "Back to source line")
    # z-prefix: domain fold/collapse commands
    |> Bindings.bind(~k(z a), :agent_toggle_focused_rail, "Toggle focused activity rail")
    |> Bindings.bind(~k(z A), :agent_toggle_all_collapse, "Toggle all collapsible blocks")
    # ]-prefix: semantic navigation (domain-specific)
    |> Bindings.bind(~k(] c), :agent_next_code_block, "Next code block")
    |> Bindings.bind(~k(] f), :timeline_next_file, "Next changed file")
    |> Bindings.bind(~k(] F), :timeline_browse_files, "Browse all changed files")
    # [-prefix: semantic navigation (domain-specific)
    |> Bindings.bind(~k([ c), :agent_prev_code_block, "Previous code block")
    |> Bindings.bind(~k([ f), :timeline_prev_file, "Previous changed file")
    # Copy (domain: structured copy, not raw yank)
    |> Bindings.bind(~k(y), :agent_copy_code_block, "Copy code block")
    |> Bindings.bind(~k(Y), :agent_copy_message, "Copy full message")
    # Input focus
    |> Bindings.bind(~k(i), :agent_focus_input, "Focus input")
    |> Bindings.bind(~k(a), :agent_focus_input, "Focus input")
    |> Bindings.bind(~k(A), :agent_focus_input, "Focus input (append)")
    |> Bindings.bind(~k(RET), :agent_activate_focused, "Activate focused item / focus input")
    # Panel
    |> Bindings.bind(~k(TAB), :agent_switch_focus, "Focus Review")
    # Search keys are intentionally left unbound here for the input stack.
    # Session
    |> Bindings.bind(~k(s), :agent_session_switcher, "Sessions")
    # Help
    |> Bindings.bind(~k(?), :agent_toggle_help, "Toggle help overlay")
    # Return to editor
    |> Bindings.bind(~k(q), :agent_close, "Return to editor")
    |> Bindings.bind(~k(ESC), :agent_dismiss_or_noop, "Dismiss/cancel")
    # Stop: the macOS platform alias of SPC a s
    |> Bindings.bind([{?., @cmd}], :agent_abort, "Stop")
  end

  # ── Insert mode bindings ───────────────────────────────────────────────────

  @spec insert_trie(boolean()) :: Bindings.node_t()
  defp insert_trie(enter_sends?) do
    build_trie(
      groups: @insert_groups,
      then: fn trie ->
        trie
        # ESC switches to input normal mode (vim-style)
        |> Bindings.bind(~k(ESC), :agent_input_to_normal, "Normal mode")
        |> bind_insert_enter_keys(enter_sends?)
        |> bind_composer_actions(enter_sends?)
        # Backspace
        |> Bindings.bind(~k(DEL), :agent_input_backspace, "Delete character")
        # Left/right arrows handled by Vim.handle_key (shared primitive).
        # Up/down arrows handled here: moves cursor OR recalls prompt history.
        |> Bindings.bind([{0xF700, 0}], :agent_input_up, "Move up / history prev")
        |> Bindings.bind([{0xF701, 0}], :agent_input_down, "Move down / history next")
        |> Bindings.bind([{57_352, 0}], :agent_input_up, "Move up / history prev")
        |> Bindings.bind([{57_353, 0}], :agent_input_down, "Move down / history next")
        |> Bindings.bind(~k(C-p), :agent_input_up, "Move up / history prev")
        |> Bindings.bind(~k(C-n), :agent_input_down, "Move down / history next")
      end
    )
  end

  @insert_enter_keys [{@enter, 0}, {@enter, @alt}, {@enter, @ctrl}]

  @doc """
  The command an Enter key runs in the Vim composer's Insert mode, or nil when that key is unbound there.

  With `:chat_enter_sends` on, the keys follow Claude Code: Enter sends, or queues while Minga works; Ctrl+Enter sends now, steering a working turn; Alt+Enter adds a new line. Off, Enter adds a new line and Alt+Enter queues, as #4055 built the composer; sending is then Normal-mode Enter or Cmd+Enter (`send_command/1`). Each key has one meaning under each setting; `test/minga/keymap/scope/agent_insert_enter_laws.exs` proves it.
  """
  @spec insert_enter_command(boolean(), Bindings.key()) :: atom() | nil
  def insert_enter_command(true, {@enter, 0}), do: :agent_send_or_queue
  def insert_enter_command(true, {@enter, @alt}), do: :agent_insert_newline
  def insert_enter_command(true, {@enter, @ctrl}), do: :agent_submit_or_newline
  def insert_enter_command(false, {@enter, 0}), do: :agent_insert_newline
  def insert_enter_command(false, {@enter, @alt}), do: :agent_queue_follow_up
  def insert_enter_command(_enter_sends?, _key), do: nil

  @doc """
  The command of the composer's send key: Normal-mode Enter, and Cmd+Enter (its macOS alias, `docs/design/keys.md` rule 5) in Insert and Normal.

  With `:chat_enter_sends` on it sends, or queues while Minga works, as Enter does in Insert. Off, it sends, steering while Minga works.
  """
  @spec send_command(boolean()) :: atom()
  def send_command(true), do: :agent_send_or_queue
  def send_command(false), do: :agent_submit_or_newline

  @spec bind_insert_enter_keys(Bindings.node_t(), boolean()) :: Bindings.node_t()
  defp bind_insert_enter_keys(trie, enter_sends?) do
    @insert_enter_keys
    |> Enum.reduce(trie, fn key, acc ->
      case insert_enter_command(enter_sends?, key) do
        nil -> acc
        command -> Bindings.bind(acc, [key], command, insert_enter_description(command))
      end
    end)
    |> bind_send_now_fallback(enter_sends?)
  end

  # Ctrl+X Ctrl+S sends now from any terminal, as in Claude Code, where Ctrl+Enter arrives as Enter without the
  # Kitty keyboard protocol. With `:chat_enter_sends` off, Cmd+Enter and Normal-mode Enter already steer.
  @spec bind_send_now_fallback(Bindings.node_t(), boolean()) :: Bindings.node_t()
  defp bind_send_now_fallback(trie, true),
    do:
      Bindings.bind(
        trie,
        ~k(C-x C-s),
        :agent_submit_or_newline,
        insert_enter_description(:agent_submit_or_newline)
      )

  defp bind_send_now_fallback(trie, false), do: trie

  @spec insert_enter_description(atom()) :: String.t()
  defp insert_enter_description(:agent_send_or_queue), do: "Send (queues while Minga works)"

  defp insert_enter_description(:agent_submit_or_newline),
    do: "Send now (steers while Minga works)"

  defp insert_enter_description(:agent_insert_newline), do: "New line"
  defp insert_enter_description(:agent_queue_follow_up), do: "Queue next message"

  # ── Input normal mode meta keys ──────────────────────────────────────────
  #
  # Vim editing keys (motions, operators, text objects, counts, visual mode)
  # are handled by the standard Mode FSM. The composer dispatch consults this
  # trie first, only in Vim Normal mode with no key sequence pending, so `q`
  # records a macro and `d` still waits for its motion.

  @spec input_normal_trie(boolean()) :: Bindings.node_t()
  defp input_normal_trie(enter_sends?) do
    build_trie(
      groups: @input_normal_groups,
      then: fn trie ->
        trie
        # A second Escape leaves input-normal and returns focus to chat navigation.
        |> Bindings.bind(~k(ESC), :agent_unfocus_input, "Back to chat nav")
        |> Bindings.bind(~k(RET), send_command(enter_sends?), send_description(enter_sends?))
        |> bind_composer_actions(enter_sends?)
      end
    )
  end

  # Composer actions with the same keys in Insert and Normal: Cmd+Enter runs the
  # send key's command (the macOS alias of Normal-mode Enter) and Cmd+. stops
  # Minga (the macOS platform alias of SPC a s). Ctrl+Enter and Alt+Enter are
  # Insert only: the key grammar allows modifiers where you type
  # (`docs/design/keys.md` rule 4).
  @spec bind_composer_actions(Bindings.node_t(), boolean()) :: Bindings.node_t()
  defp bind_composer_actions(trie, enter_sends?) do
    trie
    |> Bindings.bind([{@enter, @cmd}], send_command(enter_sends?), send_description(enter_sends?))
    |> Bindings.bind([{?., @cmd}], :agent_abort, "Stop")
  end

  @spec send_description(boolean()) :: String.t()
  defp send_description(enter_sends?),
    do: insert_enter_description(send_command(enter_sends?))

  # ── Help content ───────────────────────────────────────────────────────────

  @spec chat_help() :: [Minga.Keymap.Scope.help_group()]
  defp chat_help do
    [
      {"Composer",
       [
         {"i / a / Enter", "Focus the composer"},
         {"Enter / Cmd+Enter", "Send a draft when idle"},
         {"Enter / Cmd+Enter", "Queue Next while Minga works"},
         {"Ctrl+Enter / Ctrl+X Ctrl+S (Insert)", "Steer the running turn with the draft"},
         {"Alt+Enter (Insert)", "New line; Esc enters Normal mode"},
         {"set :chat_enter_sends, false", "Enter adds a new line in Insert and Alt+Enter queues"},
         {"Ctrl-c (Insert) / SPC a s (Normal) / Cmd+.", "Stop; the queue is kept"},
         {"Enter / Cmd+Enter", "Continue the stopped turn when offered; keep the draft"},
         {"@ (Insert)", "Choose file context for the draft"},
         {"Up / Down", "History / cursor in the composer"}
       ]},
      {"Tool approval (composer unfocused)",
       [
         {"Esc Esc (Vim)", "Leave INSERT, then leave prompt editing"},
         {"y / Enter", "Approve the displayed request once"},
         {"a", "Trust this tool for this session"},
         {"t", "Trust this tool for this turn"},
         {"n", "Deny the displayed request"},
         {"Esc", "Defer: the request stays pending"}
       ]},
      {"Navigation",
       [
         {"j / k", "Scroll down / up"},
         {"Ctrl-d / Ctrl-u", "Half page down / up"},
         {"gg / G", "Scroll to top / bottom"},
         {"/", "Search transcript"},
         {"n / N", "Next / prev search result"}
       ]},
      {"Fold / Collapse",
       [
         {"za / Enter", "Toggle focused activity rail"},
         {"zA", "Toggle all collapsible blocks"}
       ]},
      {"Jump",
       [
         {"]c / [c", "Next / prev code block"},
         {"gf", "Open source from completed step"},
         {"go", "View output from completed step"},
         {"gb", "Back to source line (after SPC a W)"}
       ]},
      {"Copy",
       [
         {"y", "Copy code block at cursor"},
         {"Y", "Copy full message at cursor"}
       ]},
      {"Agent",
       [
         {"s", "Sessions"},
         {"SPC a a / SPC '", "Switch live or saved agent"},
         {"SPC a n", "New agent"},
         {"SPC m m", "Pick agent model"},
         {"SPC m t", "Pick thinking level"},
         {"SPC m r", "Rename agent"},
         {"SPC m a", "Archive or unarchive agent"},
         {"SPC m p", "Move chat to project"},
         {"SPC m k / /tasks", "Inspect checklist"},
         {"SPC m q", "Inspect queued inputs"},
         {"SPC m h", "Read retained messages"},
         {"SPC m l", "Pick local or remote agent"},
         {"SPC m u", "Inspect session usage and context"},
         {"SPC m x", "Stop agent"},
         {"SPC f o", "Open remote file"}
       ]},
      {"Review", [{"Tab", "Open the agent's review"}]},
      {"View",
       [
         {"q / Esc", "Return to editor"},
         {"?", "This help overlay"}
       ]}
    ]
  end

  @spec cua_linux_help() :: [Minga.Keymap.Scope.help_group()]
  defp cua_linux_help do
    cua_help(
      {"Alt+. (⌥.)", "Stop; the queue is kept"},
      {"Enter", "Send a draft when idle"},
      {"Enter", "Queue Next while Minga works"},
      {"Enter", "Continue the stopped turn when offered; keep the draft"},
      {"Ctrl+C", "Copy code block"},
      {"Esc", "Return to editor"}
    )
  end

  @spec cua_macos_help() :: [Minga.Keymap.Scope.help_group()]
  defp cua_macos_help do
    cua_help(
      {"Cmd+.", "Stop; the queue is kept"},
      {"Enter / Cmd+Enter", "Send a draft when idle"},
      {"Enter / Cmd+Enter", "Queue Next while Minga works"},
      {"Enter / Cmd+Enter", "Continue the stopped turn when offered; keep the draft"},
      {"Cmd+C / Ctrl+C", "Copy code block"},
      {"Esc", "Return to editor"}
    )
  end

  @spec cua_help(
          {String.t(), String.t()},
          {String.t(), String.t()},
          {String.t(), String.t()},
          {String.t(), String.t()},
          {String.t(), String.t()},
          {String.t(), String.t()}
        ) :: [Minga.Keymap.Scope.help_group()]
  defp cua_help(
         stop_binding,
         send_binding,
         queue_binding,
         continue_binding,
         copy_binding,
         close_binding
       ) do
    [
      {"Composer",
       [
         {"Enter", "Focus the composer"},
         send_binding,
         queue_binding,
         {"Ctrl+Enter", "Steer the running turn with the draft"},
         {"Alt+Enter / Ctrl+J", "New line"},
         stop_binding,
         continue_binding,
         {"@", "Choose file context for the draft"},
         {"Up / Down", "History / cursor in the composer"}
       ]},
      {"Tool approval (composer unfocused)",
       [
         {"Esc", "Leave prompt editing"},
         {"y / Enter", "Approve the displayed request once"},
         {"a / t / l", "Choose a trust or rule grant shown on the active card"},
         {"n", "Deny the displayed request"},
         {"Esc", "Defer: the request stays pending"}
       ]},
      {"Navigation",
       [
         {"Up / Down", "Move between items"},
         {"Ctrl-d / Ctrl-u", "Half page down / up"}
       ]},
      {"Copy", [copy_binding]},
      {"Agent",
       [
         stop_binding,
         {"SPC a a / SPC '", "Switch live or saved agent"},
         {"SPC a n", "New agent"},
         {"SPC m m", "Pick agent model"},
         {"SPC m t", "Pick thinking level"},
         {"SPC m r", "Rename agent"},
         {"SPC m a", "Archive or unarchive agent"},
         {"SPC m p", "Move chat to project"},
         {"SPC m k / /tasks", "Inspect checklist"},
         {"SPC m q", "Inspect queued inputs"},
         {"SPC m h", "Read retained messages"},
         {"SPC m l", "Pick local or remote agent"},
         {"SPC m u", "Inspect session usage and context"},
         {"SPC m x", "Stop agent"},
         {"SPC f o", "Open remote file"}
       ]},
      {"Review", [{"Tab", "Open the agent's review"}]},
      {"View", [close_binding, {"?", "This help overlay"}]}
    ]
  end

  # ── CUA mode bindings ─────────────────────────────────────────────────────
  # Combined trie for CUA users in the agent panel. The Scoped handler
  # determines whether input is focused and routes accordingly; the trie
  # contains bindings for both states.

  @spec cua_trie() :: Bindings.node_t()
  defp cua_trie do
    build_trie(
      groups: @cua_groups,
      then: fn trie ->
        CUADefaults.navigation_trie()
        |> merge_trie(trie)
        # Enter: focus input if not focused, submit if focused (queueing while Minga works)
        |> Bindings.bind(~k(RET), :agent_focus_or_submit, "Focus input / submit")
        # Ctrl+Enter sends into a working turn at once, as it does from Vim Insert
        |> Bindings.bind([{@enter, @ctrl}], :agent_submit_or_newline, "Send now")
        |> Bindings.bind([{@enter, @alt}], :agent_insert_newline, "Insert newline")
        |> Bindings.bind(~k(ESC), :agent_dismiss_or_noop, "Dismiss/cancel")
        |> Bindings.bind(~k(TAB), :agent_switch_focus, "Focus Review")
        # Stop: ⌘. on macOS and Alt+. (⌥.) on Linux/terminals
        |> Bindings.bind([{?., @cmd}], :agent_abort, "Stop")
        |> Bindings.bind([{?., @alt}], :agent_abort, "Stop")
        # Cmd chords (GUI) + Ctrl fallbacks (TUI)
        |> Bindings.bind([{?c, @cmd}], :agent_copy_code_block, "Copy code block")
        |> Bindings.bind([{?v, @cmd}], :paste_system_clipboard, "Paste")
        |> Bindings.bind([{?a, @cmd}], :select_all, "Select all")
        |> Bindings.bind(~k(C-c), :agent_copy_code_block, "Copy code block")
        |> Bindings.bind(~k(C-v), :paste_system_clipboard, "Paste")
        |> Bindings.bind(~k(C-a), :select_all, "Select all")
        # Input field bindings (used when input focused)
        |> Bindings.bind(~k(DEL), :agent_input_backspace, "Delete character")
        # Arrow up/down in input: history navigation
        |> Bindings.bind([{57_352, 0}], :agent_input_up, "Move up / history prev")
        |> Bindings.bind([{57_353, 0}], :agent_input_down, "Move down / history next")
        |> Bindings.bind([{0xF700, 0}], :agent_input_up, "Move up / history prev")
        |> Bindings.bind([{0xF701, 0}], :agent_input_down, "Move down / history next")
      end
    )
  end

  # Merge two tries together (source wins on conflict).
  @spec merge_trie(Bindings.node_t(), Bindings.node_t()) :: Bindings.node_t()
  defp merge_trie(target, %Bindings.Node{children: children}) do
    Enum.reduce(children, target, fn {key, %Bindings.Node{command: cmd, description: desc}},
                                     acc ->
      if cmd do
        Bindings.bind(acc, [key], cmd, desc || "")
      else
        acc
      end
    end)
  end
end
