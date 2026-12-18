defmodule Minga.Extension.InstallProgress do
  @moduledoc """
  Reads Mix's install output and says which install stage a line starts.

  `Mix.install/2` prints a line at each step: `Resolving Hex dependencies...` when it starts choosing versions, `* Getting minga_org (Hex package)` for each package it downloads, and `==> minga_org` before it compiles each dependency. `Minga.Extension.BackgroundInstall` feeds it every complete line and moves the matching installs forward. Any other line names no stage.
  """

  @typedoc "What a line means for the installs in one batch."
  @type step ::
          {:all, :resolving | :downloading}
          | {:app, atom(), :compiling}
          | nil

  @doc """
  Returns the step `line` starts. `apps` are the batch's application names, so a compile line only names an application in the batch and never creates an atom.
  """
  @spec step(String.t(), [atom()]) :: step()
  def step(line, apps) when is_binary(line) and is_list(apps) do
    line |> String.trim() |> classify(apps)
  end

  @doc "Splits buffered output into complete lines and the unfinished rest."
  @spec lines(String.t()) :: {[String.t()], String.t()}
  def lines(text) when is_binary(text) do
    parts = String.split(text, "\n")
    {complete, [rest]} = Enum.split(parts, -1)
    {complete, rest}
  end

  @spec classify(String.t(), [atom()]) :: step()
  defp classify("Resolving Hex dependencies" <> _rest, _apps), do: {:all, :resolving}
  defp classify("* Getting " <> _rest, _apps), do: {:all, :downloading}
  defp classify("* Updating " <> _rest, _apps), do: {:all, :downloading}
  defp classify("==> " <> app, apps), do: compiling(String.trim(app), apps)
  defp classify(_line, _apps), do: nil

  @spec compiling(String.t(), [atom()]) :: step()
  defp compiling(app, apps) do
    case Enum.find(apps, &(Atom.to_string(&1) == app)) do
      nil -> nil
      found -> {:app, found, :compiling}
    end
  end
end
