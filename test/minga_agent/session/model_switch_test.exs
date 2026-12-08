defmodule MingaAgent.Session.ModelSwitchTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.ModelSwitch
  alias MingaAgent.Test.ModelSelectionFixture

  test "the same route and account is exact; anything else is a handoff" do
    selection = ModelSelectionFixture.selection(model_id: "first")

    assert ModelSwitch.transition(selection, selection) == :exact
    assert ModelSwitch.transition(nil, selection) == :handoff

    assert ModelSwitch.transition(selection, ModelSelectionFixture.selection(model_id: "second")) ==
             :handoff
  end

  describe "thinking_level/4" do
    @supported ["off", "low", "medium", "high"]

    test "the model's own level comes first, then the default, then the level in use" do
      assert ModelSwitch.thinking_level(@supported, "low", "high", "medium") == "low"
      assert ModelSwitch.thinking_level(@supported, nil, "high", "medium") == "high"
      assert ModelSwitch.thinking_level(@supported, nil, nil, "medium") == "medium"
      assert ModelSwitch.thinking_level(@supported, nil, nil, nil) == "off"
    end

    test "an unsupported level moves up to the nearest supported one, or down when none is higher" do
      assert ModelSwitch.thinking_level(@supported, "minimal", nil, nil) == "low"
      assert ModelSwitch.thinking_level(@supported, "xhigh", nil, nil) == "high"
      assert ModelSwitch.thinking_level(["off"], nil, "high", nil) == "off"
      assert ModelSwitch.thinking_level(@supported, "unknown", nil, nil) == "off"
      assert ModelSwitch.thinking_level([], "high", nil, nil) == nil
    end
  end
end
