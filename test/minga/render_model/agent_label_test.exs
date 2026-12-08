defmodule Minga.RenderModel.AgentLabelTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.AgentLabel

  test "single-agent frames stay quiet as Minga regardless of goal" do
    assert AgentLabel.display_label("Fix auth lookup in controller", false) == "Minga"
    assert AgentLabel.display_label("", false) == "Minga"
    assert AgentLabel.display_label(nil, false) == "Minga"
  end

  test "multi-agent frames normalize whitespace and truncate long goals cleanly" do
    assert AgentLabel.display_label("  Fix\nauth   lookup ", true) == "Fix auth lookup"
    assert AgentLabel.display_label("   ", true) == "Minga"
    assert AgentLabel.display_label(nil, true) == "Minga"

    for placeholder <- [
          "New task",
          "Minga task",
          "Untitled task",
          "New agent",
          "New background agent",
          "Untitled agent"
        ] do
      assert AgentLabel.display_label(placeholder, true) == "Minga"
    end

    long = "Investigate intermittent connection pool exhaustion under load"
    truncated = AgentLabel.display_label(long, true)
    assert String.ends_with?(truncated, "…")
    assert String.length(truncated) == 24
    assert AgentLabel.short(long) == truncated
  end
end
