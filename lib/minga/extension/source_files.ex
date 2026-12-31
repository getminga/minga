defmodule Minga.Extension.SourceFiles do
  @moduledoc """
  Selects the Elixir source files Minga compiles for a path or git extension.

  An extension directory that is a Mix project (it has a `mix.exs`) compiles only `lib/**/*.ex`, the sources Mix itself builds for production. That keeps fetched dependencies in `deps/`, build output in `_build/`, and test support modules out of the editor. A plain directory of `.ex` files compiles every `.ex` file except those under `deps/`, `_build/`, `test/`, or a hidden directory.
  """

  @excluded_dirs ~w(deps _build test)

  @doc "Returns the sorted absolute paths of the source files to compile under `root`."
  @spec list(String.t()) :: [String.t()]
  def list(root) when is_binary(root),
    do: list(root, File.regular?(Path.join(root, "mix.exs")))

  @doc "Selects sources using the already captured presence of a Mix manifest."
  @spec list(String.t(), boolean()) :: [String.t()]
  def list(root, mix_project?) do
    root
    |> candidates(mix_project?)
    |> Enum.sort()
  end

  @doc "Selects production Elixir files from paths in a pinned Git tree."
  @spec from_revision(String.t(), [String.t()], boolean()) :: [String.t()]
  def from_revision(root, paths, mix_project?) do
    paths
    |> Enum.filter(fn path ->
      String.ends_with?(path, ".ex") and revision_source?(path, mix_project?)
    end)
    |> Enum.map(&Path.join(root, &1))
    |> Enum.sort()
  end

  @spec revision_source?(String.t(), boolean()) :: boolean()
  defp revision_source?(path, true),
    do:
      String.starts_with?(path, "lib/") and
        not Enum.any?(Path.split(path), &String.starts_with?(&1, "."))

  defp revision_source?(path, false) do
    not excluded?(path) and not String.starts_with?(Path.basename(path), ".")
  end

  @spec candidates(String.t(), boolean()) :: [String.t()]
  defp candidates(root, mix_project?) do
    if mix_project? do
      root |> Path.join("lib/**/*.ex") |> Path.wildcard()
    else
      root
      |> Path.join("**/*.ex")
      |> Path.wildcard()
      |> Enum.reject(&excluded?(Path.relative_to(&1, root)))
    end
  end

  @spec excluded?(String.t()) :: boolean()
  defp excluded?(relative) do
    relative
    |> Path.split()
    |> Enum.drop(-1)
    |> Enum.any?(fn dir -> dir in @excluded_dirs or String.starts_with?(dir, ".") end)
  end
end
