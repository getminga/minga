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
    case capture_mix_exs(dir) do
      {:ok, mix_exs} -> mix_requirement(mix_exs)
      {:error, _reason} -> nil
    end
  end

  @doc "Captures the bounded Mix manifest for source selection, compatibility, and fingerprinting."
  @spec capture_mix_exs(String.t()) :: {:ok, binary() | nil} | {:error, term()}
  def capture_mix_exs(dir) do
    case Minga.SecureFile.read(Path.join(dir, "mix.exs"), 256 * 1024) do
      {:error, {:file_read_failed, _path, :enoent}} -> {:ok, nil}
      result -> result
    end
  end

  @doc "Rejects an SDK manifest edit made while the admitted source bytes were being captured."
  @spec verify_mix_exs(String.t(), keyword()) :: :ok | {:error, term()}
  def verify_mix_exs(dir, opts) do
    case Keyword.fetch(opts, :captured_mix_exs) do
      :error ->
        :ok

      {:ok, captured} ->
        case capture_mix_exs(dir) do
          {:ok, ^captured} -> :ok
          {:ok, _changed} -> {:error, {:extension_mix_exs_changed_during_snapshot, dir}}
          {:error, _reason} = error -> error
        end
    end
  end

  @doc "Finds the SDK requirement in the exact captured Mix manifest bytes."
  @spec mix_requirement(binary() | nil) :: String.t() | nil
  def mix_requirement(nil), do: nil

  def mix_requirement(binary) do
    case Code.string_to_quoted(binary) do
      {:ok, ast} -> find_minga_sdk_requirement(ast)
      {:error, _reason} -> nil
    end
  end

  @doc "Adds the exact captured manifest to the source fingerprint input."
  @spec fingerprint_mix_exs(iodata(), keyword()) :: iodata()
  def fingerprint_mix_exs(payload, opts) do
    case Keyword.get(opts, :captured_mix_exs) do
      nil -> payload
      mix_exs -> [payload, "mix.exs", 0, <<byte_size(mix_exs)::32>>, mix_exs]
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
