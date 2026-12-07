defmodule Minga.Keymap.Scope.AgentInsertEnterLaws do
  # Lynx launches Lake for each law and therefore cannot run in an async ExUnit case.
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  use Lynx.Case

  alias Minga.Keymap.Scope.Agent

  # The Enter keys of the Vim composer's Insert mode (#5242): ↩, ⌥↩ and ⌃↩.
  @enter {13, 0}
  @alt_enter {13, 0x04}
  @ctrl_enter {13, 0x02}

  laws "with :chat_enter_sends on, the composer's Enter keys follow Claude Code" do
    law(enter_sends_or_queues(),
      expects: Agent.insert_enter_command(true, @enter) === :agent_send_or_queue,
      proof: ~LEAN"rfl"
    )

    law(ctrl_enter_sends_now(),
      expects: Agent.insert_enter_command(true, @ctrl_enter) === :agent_submit_or_newline,
      proof: ~LEAN"rfl"
    )

    law(alt_enter_adds_a_new_line(),
      expects: Agent.insert_enter_command(true, @alt_enter) === :agent_insert_newline,
      proof: ~LEAN"rfl"
    )

    law(normal_enter_matches_insert_enter(),
      expects: Agent.send_command(true) === Agent.insert_enter_command(true, @enter),
      proof: ~LEAN"rfl"
    )
  end

  laws "with :chat_enter_sends off, the composer keeps the keys #4055 gave it" do
    law(enter_adds_a_new_line(),
      expects: Agent.insert_enter_command(false, @enter) === :agent_insert_newline,
      proof: ~LEAN"rfl"
    )

    law(alt_enter_queues(),
      expects: Agent.insert_enter_command(false, @alt_enter) === :agent_queue_follow_up,
      proof: ~LEAN"rfl"
    )

    law(ctrl_enter_is_unbound(),
      expects: Agent.insert_enter_command(false, @ctrl_enter) === nil,
      proof: ~LEAN"rfl"
    )

    law(normal_enter_sends_and_steers(),
      expects: Agent.send_command(false) === :agent_submit_or_newline,
      proof: ~LEAN"rfl"
    )
  end
end
