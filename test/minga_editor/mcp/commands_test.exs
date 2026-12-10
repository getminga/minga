defmodule MingaEditor.MCP.CommandsTest do
  use ExUnit.Case, async: true

  alias MingaEditor.MCP.Commands

  @expected_names ~w(
    agent_cycle_thinking agent_focus_composer agent_new agent_next agent_pick_model
    agent_pick_thinking agent_previous agent_queue agent_send agent_set_model
    agent_set_thinking agent_steer agent_stop agent_switcher agent_toggle
    completion_accept completion_dismiss composer_clear composer_insert picker_accept
    picker_close queue_close queue_edit queue_next queue_open queue_previous
    queue_put_back_after queue_put_back_before queue_remove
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

  describe "describe/1" do
    test "records typed text by its length, not its content" do
      {:ok, command} = Commands.validate("composer_insert", %{"text" => "secret plan"})
      assert Commands.describe(command) == "composer_insert (11 characters)"
    end

    test "names the command and its arguments" do
      {:ok, command} = Commands.validate("agent_set_thinking", %{"level" => "low"})
      assert Commands.describe(command) == "agent_set_thinking low"

      {:ok, command} = Commands.validate("picker_accept", %{"index" => 1})
      assert Commands.describe(command) == "picker_accept 1"
    end
  end
end
