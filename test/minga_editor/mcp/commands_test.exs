defmodule MingaEditor.MCP.CommandsTest do
  use ExUnit.Case, async: true

  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelSelection.Credential.ApiKey
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.Test.ModelPickerSession
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaEditor.MCP.Commands
  alias MingaEditor.State.Search
  alias MingaEditor.UI.Picker.AgentConnectionSource
  alias MingaEditor.UI.Picker.AgentModelSource
  alias MingaEditor.UI.Picker.AgentSessionSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ThinkingLevelSource

  @expected_names ~w(
    agent_cycle_thinking agent_focus_composer agent_new agent_next agent_pick_model
    agent_pick_thinking agent_previous agent_queue agent_send agent_set_model
    agent_set_thinking agent_steer agent_stop agent_switcher agent_toggle
    completion_accept completion_dismiss composer_clear composer_insert picker_accept
    picker_close queue_close queue_edit queue_next queue_open queue_previous
    queue_put_back_after queue_put_back_before queue_remove queue_send_now
  )

  describe "the command list" do
    test "is exactly the documented list" do
      assert Commands.names() == Enum.sort(@expected_names)
    end

    test "has no shell, config, evaluation, extension, keystroke or approval command" do
      for name <- Commands.names(),
          word <-
            ~w(shell exec eval config extension install key keys approve trust deny answer palette) do
        refute String.contains?(name, word), "#{name} looks like it reaches #{word}"
      end
    end

    test "every definition describes its arguments" do
      for definition <- Commands.definitions() do
        assert is_binary(definition["description"]) and definition["description"] != ""
        assert is_map(definition["arguments"])
      end
    end

    test "slash commands that change permissions, credentials or extensions are not allowed" do
      allowed = Commands.allowed_slash_commands()

      for denied <- ~w(trust exec auth login memory export budget skill) do
        refute denied in allowed
      end

      assert "model" in allowed
      assert "thinking" in allowed
    end

    test "picker_accept is limited to the model, thinking level and agent switcher pickers" do
      assert Enum.sort(Commands.accept_pickers()) ==
               Enum.sort([
                 MingaEditor.UI.Picker.AgentModelSource,
                 MingaEditor.UI.Picker.ThinkingLevelSource,
                 MingaEditor.UI.Picker.AgentSessionSource
               ])
    end
  end

  describe "validate/2" do
    test "refuses names that are not on the list" do
      for name <- ["execute_ex_command", "agent_approve_tool", "shell", "", "AGENT_SEND"] do
        assert {:error, :unknown_command} = Commands.validate(name, %{})
      end

      assert {:error, :unknown_command} = Commands.validate(:agent_send, %{})
    end

    test "refuses arguments a command does not take" do
      assert {:error, :invalid_arguments} = Commands.validate("agent_send", %{"text" => "hi"})
      assert {:error, :invalid_arguments} = Commands.validate("composer_insert", %{})
      assert {:error, :invalid_arguments} = Commands.validate("composer_insert", %{"text" => ""})

      assert {:error, :invalid_arguments} =
               Commands.validate("composer_insert", %{"text" => <<0xFF>>})

      assert {:error, :invalid_arguments} =
               Commands.validate("composer_insert", %{"text" => String.duplicate("a", 16_385)})

      assert {:error, :invalid_arguments} =
               Commands.validate("agent_set_thinking", %{"level" => "max"})

      assert {:error, :invalid_arguments} =
               Commands.validate("agent_set_model", %{"model" => " "})

      for model <- ["gpt\nMCP command: agent_send", "gpt\e[2J", <<0xFF>>] do
        assert {:error, :invalid_arguments} =
                 Commands.validate("agent_set_model", %{"model" => model})
      end

      assert {:error, :invalid_arguments} = Commands.validate("picker_accept", %{"index" => -1})

      assert {:error, :invalid_arguments} =
               Commands.validate("picker_accept", %{"index" => 0, "label" => "x"})

      assert {:error, :invalid_arguments} = Commands.validate("agent_send", "args")
    end

    test "accepts each command with the arguments it takes" do
      assert {:ok, %{name: "agent_send", args: %{}}} = Commands.validate("agent_send", %{})

      assert {:ok, %{name: "composer_insert", args: %{text: "/mo"}}} =
               Commands.validate("composer_insert", %{"text" => "/mo"})

      assert {:ok, %{args: %{index: nil}}} = Commands.validate("completion_accept", %{})
      assert {:ok, %{args: %{index: 2}}} = Commands.validate("completion_accept", %{"index" => 2})

      assert {:ok, %{args: %{level: "high"}}} =
               Commands.validate("agent_set_thinking", %{"level" => "high"})

      assert {:ok, %{args: %{label: "Sonnet", index: nil}}} =
               Commands.validate("picker_accept", %{"label" => "Sonnet"})
    end
  end

  describe "allowed_choice/2" do
    test "the model picker allows model rows and refuses every connection action" do
      api =
        ModelSelectionFixture.selection(
          model_id: "gpt-4o",
          display_name: "GPT-4o",
          credential: ApiKey.new("openai", :file)
        )

      codex =
        ModelSelectionFixture.selection(
          request_provider: :openai_codex,
          model_id: "gpt-5",
          display_name: "GPT-5"
        )

      candidates =
        for selection <- [api, codex],
            do: %ModelCandidate{selection: selection, favorite: false, current: false}

      session = start_supervised!({ModelPickerSession, candidates})
      ctx = picker_context(session)
      items = AgentModelSource.candidates(ctx)

      {models, [connect]} = Enum.split_with(items, &match?({:model, _}, &1.meta.intent))
      assert Enum.map(models, & &1.label) == ["GPT-4o", "GPT-5"]
      for item <- models, do: assert(:ok = Commands.allowed_choice(AgentModelSource, item))

      assert {:error, :choice_not_allowed} = Commands.allowed_choice(AgentModelSource, connect)

      {:stay_open, {:nested, AgentConnectionSource, child}} =
        AgentModelSource.selection_disposition(connect, ctx.picker_ui.context)

      actions = AgentConnectionSource.candidates(%{ctx | picker_ui: %{context: child}})
      labels = Enum.map(actions, & &1.label)
      assert "Sign out of ChatGPT" in labels
      assert "Remove openai API key" in labels
      assert "Retry current connection" in labels

      for item <- actions do
        assert {:error, :choice_not_allowed} = Commands.allowed_choice(AgentModelSource, item),
               "#{item.label} must not be choosable"

        assert {:error, :choice_not_allowed} =
                 Commands.allowed_choice(AgentConnectionSource, item)
      end
    end

    test "provider rows pick a provider's model" do
      for intent <- [{:provider, "anthropic"}, {:provider_model, "anthropic", "claude"}] do
        item = %Item{id: intent, label: "x", meta: %{intent: intent}}
        assert :ok = Commands.allowed_choice(AgentModelSource, item)
      end
    end

    test "the agent switcher allows switching and paging, not archiving or importing" do
      live = %Item{id: {"c1", {:live, self()}}, label: "Live"}
      saved = %Item{id: {"c2", {:disk, :origin}}, label: "Saved"}
      page = %Item{id: {:archive_navigation, :context}, label: "Archived"}
      archive = %Item{id: {:archive_session, :displayed, true}, label: "Archive"}
      import = %Item{id: {:source, {:legacy_import, {"c1", self()}}}, label: "Import"}
      remote = %Item{id: {"r1", {:remote, "host", "s", self(), "token"}}, label: "Remote"}

      for item <- [live, saved, page],
          do: assert(:ok = Commands.allowed_choice(AgentSessionSource, item))

      for item <- [archive, import, remote] do
        assert {:error, :choice_not_allowed} = Commands.allowed_choice(AgentSessionSource, item)
      end

      assert :ok = Commands.allowed_choice(ThinkingLevelSource, %Item{id: "high", label: "High"})
    end
  end

  describe "describe/1" do
    test "records typed text by its length, not its content" do
      {:ok, command} = Commands.validate("composer_insert", %{"text" => "secret plan"})
      assert Commands.describe(command) == "composer_insert (11 characters)"
    end

    test "quotes a model name so it reads as one value" do
      {:ok, command} = Commands.validate("agent_set_model", %{"model" => "openai:gpt-5"})
      assert Commands.describe(command) == ~s(agent_set_model "openai:gpt-5")
    end

    test "names the command and its arguments" do
      {:ok, command} = Commands.validate("agent_set_thinking", %{"level" => "low"})
      assert Commands.describe(command) == "agent_set_thinking low"

      {:ok, command} = Commands.validate("picker_accept", %{"index" => 1})
      assert Commands.describe(command) == "picker_accept 1"
    end
  end

  defp picker_context(session) do
    target = ConnectionTarget.new(session, "fixture-conversation", nil, make_ref())

    snapshot = %ConnectionSnapshot{
      target: target,
      credential_readiness: :configured,
      provider_phase: :running,
      model_selection: nil,
      operation: :idle,
      problem: nil
    }

    %Context{
      buffers: %MingaEditor.State.Buffers{},
      editing: MingaEditor.VimState.new(),
      search: %Search{},
      viewport: MingaEditor.Viewport.new(80, 24),
      agent_session: session,
      picker_ui: %{context: %{target: target, connection: snapshot, connection_prompt: nil}},
      capabilities: %{},
      theme: MingaEditor.UI.Theme.get!(:catppuccin_frappe)
    }
  end
end
