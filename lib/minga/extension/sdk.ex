defmodule Minga.Extension.Sdk do
  @moduledoc """
  Reports the `minga_sdk` version implemented by the running Minga editor and checks extension SDK requirements.
  """

  @sdk_mix_exs Path.expand("../../../sdk/mix.exs", __DIR__)
  @external_resource @sdk_mix_exs
  @sdk_version (case Regex.run(~r/@version\s+"([^"]+)"/, File.read!(@sdk_mix_exs)) do
                  [_, version] -> version
                end)

  @doc "Returns the `minga_sdk` version implemented by this Minga build."
  @spec version() :: String.t()
  def version, do: @sdk_version

  @doc """
  Checks whether `requirement` is satisfied by the running Minga's SDK version (or `provided` when given).

  Returns `:ok` when compatible, or `{:error, message}` naming the required and provided versions.
  """
  @spec check_requirement(atom(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def check_requirement(name, requirement, provided \\ @sdk_version)
      when is_atom(name) and is_binary(requirement) and is_binary(provided) do
    case Version.parse_requirement(requirement) do
      {:ok, req} ->
        if Version.match?(provided, req) do
          :ok
        else
          {:error,
           "extension #{name} requires minga_sdk #{requirement}, but this Minga provides #{provided}"}
        end

      :error ->
        {:error,
         "extension #{name} declares invalid minga_sdk requirement: #{inspect(requirement)}"}
    end
  end

  @doc """
  Extracts a `:minga_sdk` version requirement from a `mix.exs` file in `dir`, if present.

  Parses the file's AST without evaluating code so incompatible extensions fail before running anything.
  """
  @spec read_mix_exs_requirement(String.t()) :: String.t() | nil
  def read_mix_exs_requirement(dir) when is_binary(dir) do
    mix_exs = Path.join(dir, "mix.exs")

    if File.regular?(mix_exs) do
      with {:ok, contents} <- File.read(mix_exs),
           {:ok, ast} <- Code.string_to_quoted(contents) do
        find_minga_sdk_requirement(ast)
      else
        _ -> nil
      end
    else
      nil
    end
  end

  @spec find_minga_sdk_requirement(Macro.t()) :: String.t() | nil
  defp find_minga_sdk_requirement(ast) do
    {_ast, found} =
      Macro.prewalk(ast, nil, fn
        {:minga_sdk, req}, nil when is_binary(req) -> {nil, req}
        {:{}, _meta, [:minga_sdk, req, _opts]}, nil when is_binary(req) -> {nil, req}
        node, acc -> {node, acc}
      end)

    found
  end
end
