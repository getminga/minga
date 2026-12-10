defmodule Minga.Keymap.Scope.AgentComposerHintsTest do
  @moduledoc "The composer's key hints name keys the Agent scope binds, for each focus, frontend and turn."
  use ExUnit.Case, async: true

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Scope.Agent, as: AgentScope

  @enter 13
  @escape 27
  @ctrl 0x02
  @alt 0x04
  @cmd 0x08

  # Each hint's keys as the scope state and key sequence that runs them.
  @hint_keys %{
    "⌘↩" => [{@enter, @cmd}],
    "⌥↩" => [{@enter, @alt}],
    "⌃↩" => [{@enter, @ctrl}],
    "↩" => [{@enter, 0}],
    "⌘." => [{?., @cmd}],
    "esc" => [{@escape, 0}],
    "i" => [{?i, 0}],
    "⌃C" => [{?c, 0x02}]
  }

  # Hints made of more than one press, checked on their own below.
  @sequences ["esc ↩", "SPC a s", "⌃X ⌃S"]

  # Each composer setting as hint options and the keymap context it stands for.
  @settings [
    {[enter_sends: true, ctrl_enter: true, busy: true], [chat_enter_sends: true]},
    {[enter_sends: true, ctrl_enter: false], [chat_enter_sends: true]},
    {[enter_sends: false], [chat_enter_sends: false]}
  ]

  test "the hints for each focus, frontend and turn" do
    assert AgentScope.composer_key_hints(:insert, native_gui: true, ctrl_enter: true) ==
             [{"↩", "send"}, {"⌥↩", "new line"}, {"esc", "normal"}]

    # While the turn is busy ↩ queues, as in Claude Code, and ⌃↩ sends now where the frontend can send it.
    assert AgentScope.composer_key_hints(:insert,
             native_gui: true,
             working: true,
             busy: true,
             ctrl_enter: true
           ) ==
             [
               {"⌘.", "stop"},
               {"↩", "queue"},
               {"⌃↩", "send now"},
               {"⌥↩", "new line"},
               {"esc", "normal"}
             ]

    # Once a message waits and the draft is empty, a second ↩ sends the first queued message now.
    assert AgentScope.composer_key_hints(:insert,
             native_gui: true,
             working: true,
             busy: true,
             sends_queued: true,
             ctrl_enter: true
           ) ==
             [
               {"⌘.", "stop"},
               {"↩", "send queued now"},
               {"⌃↩", "send now"},
               {"⌥↩", "new line"},
               {"esc", "normal"}
             ]

    # A terminal without the Kitty keyboard protocol sends ⌃↩ as ↩, which queues, so it hints ⌃X ⌃S to send now.
    assert AgentScope.composer_key_hints(:insert, native_gui: false, working: true, busy: true) ==
             [
               {"⌃C", "stop"},
               {"↩", "queue"},
               {"⌃X ⌃S", "send now"},
               {"⌥↩", "new line"},
               {"esc", "normal"}
             ]

    assert AgentScope.composer_key_hints(:insert, native_gui: true, enter_sends: false) ==
             [{"⌘↩", "send"}, {"⌥↩", "queue"}, {"esc", "normal"}]

    assert AgentScope.composer_key_hints(:insert,
             native_gui: false,
             working: true,
             busy: true,
             enter_sends: false
           ) ==
             [{"⌃C", "stop"}, {"esc ↩", "send"}, {"⌥↩", "queue"}, {"esc", "normal"}]

    assert AgentScope.composer_key_hints(:normal, native_gui: false, working: true, busy: true) ==
             [{"SPC a s", "stop"}, {"↩", "queue"}, {"i", "insert"}]

    assert AgentScope.composer_key_hints(:normal,
             native_gui: false,
             working: true,
             busy: true,
             enter_sends: false
           ) ==
             [{"SPC a s", "stop"}, {"↩", "send"}, {"i", "insert"}]

    # ⌃C copies with desktop shortcuts, so the terminal hints no stop key there.
    assert AgentScope.composer_key_hints(:cua, native_gui: false, working: true) ==
             [{"↩", "send"}, {"⌥↩", "new line"}]

    # A turn waiting for an approval can be stopped but is not busy, so ↩ sends.
    assert AgentScope.composer_key_hints(:normal, native_gui: true, working: true) ==
             [{"⌘.", "stop"}, {"↩", "send"}, {"i", "insert"}]

    assert AgentScope.composer_key_hints(:normal, stopped: true) ==
             [{"↩", "continue"}, {"i", "insert"}]

    assert AgentScope.composer_key_hints(:cua, native_gui: true, working: true) ==
             [{"⌘.", "stop"}, {"↩", "send"}, {"⌥↩", "new line"}]

    # Desktop shortcuts queue with ↩ while the turn is busy too, and send now with ⌃↩.
    assert AgentScope.composer_key_hints(:cua,
             native_gui: true,
             working: true,
             busy: true,
             ctrl_enter: true
           ) ==
             [{"⌘.", "stop"}, {"↩", "queue"}, {"⌃↩", "send now"}, {"⌥↩", "new line"}]
  end

  test "while a turn works, the stop hint comes first wherever a stop key exists, so a narrow composer loses it last" do
    for focus <- [:insert, :normal, :cua], native <- [true, false] do
      hints = AgentScope.composer_key_hints(focus, native_gui: native, working: true)
      stops = Enum.filter(hints, fn {_keys, action} -> action == "stop" end)

      case stops do
        [stop] -> assert hd(hints) == stop
        # Desktop shortcuts in a terminal have no stop key.
        [] -> assert {focus, native} == {:cua, false}
      end
    end
  end

  test "a failed start's remedy owns ↩ wherever ↩ sends, so no hint offers to send" do
    for native <- [true, false], working <- [true, false] do
      opts = [native_gui: native, working: working, remedy: true]

      assert AgentScope.composer_key_hints(:insert, opts) == []
      assert AgentScope.composer_key_hints(:normal, opts) == []
      assert AgentScope.composer_key_hints(:cua, opts) == []

      assert AgentScope.composer_key_hints(:insert, [enter_sends: false] ++ opts) == [
               {"↩", "new line"},
               {"esc", "normal"}
             ]
    end
  end

  test "Visual and the other Vim modes hint only the way back to Normal, whatever the turn does" do
    for native <- [true, false], working <- [true, false], stopped <- [true, false] do
      opts = [native_gui: native, working: working, stopped: stopped]

      assert AgentScope.composer_key_hints(:other_mode, opts) == [{"esc", "normal"}]
    end
  end

  test "every single-key hint is bound in the state it is shown in" do
    for {focus, state} <- [insert: :insert, normal: :input_normal, cua: :cua],
        native <- [true, false],
        working <- [true, false],
        {setting, context} <- @settings,
        {keys, _action} <-
          AgentScope.composer_key_hints(
            focus,
            [native_gui: native, working: working] ++ setting
          ),
        keys not in @sequences,
        sequence = Map.fetch!(@hint_keys, keys),
        # `i` and `esc` in the composer's Normal mode are Vim's own keys, handled by the Mode FSM.
        not (focus == :normal and keys in ["i", "esc"]) do
      trie = AgentScope.keymap(state, context)

      assert match?({:command, _}, Bindings.lookup(trie, hd(sequence))),
             "#{keys} is shown in #{focus} but #{state} binds nothing for it"
    end
  end

  test "a leader hint is shown only where the leader is reached, never where letters type text" do
    for focus <- [:insert, :cua], native <- [true, false], working <- [true, false] do
      keys =
        for {keys, _} <-
              AgentScope.composer_key_hints(focus, native_gui: native, working: working),
            do: keys

      refute "SPC a s" in keys, "#{focus} must not hint SPC a s, where SPC types a space"
    end
  end

  test "each Enter hint runs the command it names, under each setting" do
    expected = %{
      true => %{
        {"↩", "send"} => :agent_send_or_queue,
        {"↩", "queue"} => :agent_send_or_queue,
        {"↩", "send queued now"} => :agent_send_or_queue,
        {"⌃↩", "send now"} => :agent_submit_or_newline,
        {"⌥↩", "new line"} => :agent_insert_newline
      },
      false => %{
        {"⌘↩", "send"} => :agent_submit_or_newline,
        {"⌥↩", "queue"} => :agent_queue_follow_up
      }
    }

    for enter_sends <- [true, false],
        native <- [true, false],
        busy <- [true, false],
        sends_queued <- [true, false],
        ctrl_enter <- [true, false],
        opts = [
          native_gui: native,
          busy: busy,
          sends_queued: sends_queued,
          ctrl_enter: ctrl_enter,
          enter_sends: enter_sends
        ],
        {keys, _action} = hint <- AgentScope.composer_key_hints(:insert, opts),
        command = get_in(expected, [enter_sends, hint]) do
      [key] = Map.fetch!(@hint_keys, keys)

      assert Bindings.lookup(AgentScope.keymap(:insert, chat_enter_sends: enter_sends), key) ==
               {:command, command},
             "#{inspect(hint)} in Insert with :chat_enter_sends #{enter_sends}"
    end
  end

  test "⌃X ⌃S steers from Insert while ↩ sends, and is unbound with :chat_enter_sends off" do
    sequence = [{?x, @ctrl}, {?s, @ctrl}]

    assert {:command, :agent_submit_or_newline, _description} =
             Bindings.lookup_sequence(AgentScope.keymap(:insert, []), sequence)

    assert match?(
             {:prefix, _},
             Bindings.lookup(AgentScope.keymap(:insert, []), {?x, @ctrl})
           )

    assert Bindings.lookup(AgentScope.keymap(:insert, chat_enter_sends: false), {?x, @ctrl}) ==
             :not_found
  end

  test "a stop hint runs a stop where it is shown" do
    stops = [:agent_abort, :agent_ctrl_c]

    for {focus, state} <- [insert: :insert, normal: :input_normal, cua: :cua],
        native <- [true, false],
        {keys, "stop"} <- AgentScope.composer_key_hints(focus, native_gui: native, working: true),
        keys != "SPC a s" do
      trie = AgentScope.keymap(state, [])
      [key] = Map.fetch!(@hint_keys, keys)
      assert {:command, command} = Bindings.lookup(trie, key)
      assert command in stops, "#{keys} is hinted to stop in #{focus} but runs #{command}"
    end
  end
end
