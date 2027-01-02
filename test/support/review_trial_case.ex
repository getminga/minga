defmodule Minga.Test.ReviewTrialCase do
  @moduledoc "Runs editor tests that install real trial modules in their own BEAM instance."

  import ExUnit.Assertions

  @child_flag "MINGA_REVIEW_TRIAL_TEST_CHILD"

  @doc "Runs the enclosing test in a fresh VM so its code and admission journal are private."
  @spec with_private_vm(String.t(), pos_integer(), (-> term())) :: term()
  def with_private_vm(file, line, run) do
    if System.get_env(@child_flag) == "1" do
      run.()
    else
      {output, status} =
        System.cmd("mix", ["test", "--no-compile", "#{file}:#{line}"],
          env: [{@child_flag, "1"}, {"MIX_ENV", "test"}],
          stderr_to_stdout: true
        )

      assert status == 0, output
    end
  end
end
