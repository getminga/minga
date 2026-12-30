defmodule MingaAgent.ConfigTest do
  @moduledoc "Tests for the centralized Agent.Config module."
  use ExUnit.Case, async: true

  alias Minga.Config.Options
  alias MingaAgent.Config

  describe "resolve/1" do
    test "uses the available default model only when no model is configured" do
      available = fn -> "anthropic:available" end
      assert resolve(%{}, available).model == "anthropic:available"

      config =
        resolve(%{agent_model: "openai:chosen"}, fn ->
          flunk("the model catalog should not be queried with an explicit model")
        end)

      assert config.model == "openai:chosen"
      assert config.selection_intent == %{"model" => "openai:chosen"}
    end

    test "struct defaults match Options defaults" do
      options = start_supervised!({Options, name: nil})

      config =
        Config.resolve(
          read_option: fn key, _default -> Options.get(options, key) end,
          find_default_model: fn -> nil end,
          read_extension_hooks: fn -> [] end
        )

      assert config.max_tokens == 16_384
      assert config.max_turns == 100
      assert config.max_retries == 3
      assert config.max_cost == nil
      assert config.tool_approval == :none
      assert %Config{}.tool_approval == :none

      assert config.destructive_tools ==
               ~w(write_file edit_file delete_file shell git_stage git_commit rename set_worktree move_to_project)

      assert config.destructive_tools == %Config{}.destructive_tools

      assert config.agent_hooks == []
      assert config.prompt_cache == true
      assert config.approval_timeout_ms == 300_000
      assert config.subagent_timeout_ms == 300_000
      assert config.shell_debounce_ms == 200
      assert config.max_file_size == 256 * 1024
      assert config.max_image_size == 5 * 1024 * 1024
      assert config.max_mention_candidates == 10
      assert config.memory_max_tokens == 4_000
      assert config.notify_terminal == :off
      assert config.panel_split == 65
      assert config.diff_size_threshold == 1_048_576
      assert config.session_retention_days == 30
      assert config.save_debounce_ms == 500
      assert config.mcp_servers == []
    end
  end

  describe "MCP config" do
    test "defaults to an empty list" do
      assert resolve().mcp_servers == []
    end

    test "keeps raw server maps so provider startup can report config errors" do
      raw_config = [%{name: "local"}]
      assert resolve(%{agent_mcp_servers: raw_config}).mcp_servers == raw_config
    end
  end

  test "without a configured model or an available route, the model is unconfigured" do
    assert resolve().model == Config.unconfigured_model()
  end

  describe "model spec parsing" do
    test "supports provider:model and model@provider forms" do
      assert Config.split_model_spec("anthropic:claude-sonnet-4") ==
               {"claude-sonnet-4", "anthropic"}

      assert Config.split_model_spec("claude-sonnet-4@anthropic") ==
               {"claude-sonnet-4", "anthropic"}

      assert Config.strip_provider_prefix("claude-sonnet-4@anthropic") ==
               "claude-sonnet-4"

      assert Config.extract_provider_prefix("claude-sonnet-4@anthropic") == "anthropic"
    end
  end

  describe "normalize_hooks/1" do
    test "normalizes PreToolUse hooks from config maps" do
      assert [hook] =
               Config.normalize_hooks([
                 %{event: "PreToolUse", tool: "shell", command: "echo policy >&2"}
               ])

      assert hook.event == :pre_tool_use
      assert hook.tool_pattern == "shell"
      assert hook.command == "echo policy >&2"
      assert hook.timeout_ms == 30_000
    end
  end

  defp resolve(values \\ %{}, find_default \\ fn -> nil end) do
    Config.resolve(
      read_option: &Map.get(values, &1, &2),
      find_default_model: find_default,
      read_extension_hooks: fn -> [] end
    )
  end

end
