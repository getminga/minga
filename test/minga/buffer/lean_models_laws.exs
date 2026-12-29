defmodule Minga.Buffer.LeanModelsLaws do
  # The isolated law lane installs the root toolchain and starts Lean as an OS process.
  use ExUnit.Case, async: false

  @moduletag timeout: 120_000

  for model <- ~w(RevisionReview CursorBounds) do
    test "#{model} checks without proof holes" do
      file = Path.join([__DIR__, "lean", unquote(model) <> ".lean"])

      {diagnostics, status} =
        System.cmd("lean", ["-DwarningAsError=true", file], stderr_to_stdout: true)

      assert status == 0, diagnostics
    end
  end
end
