defmodule Minga.LiveDefinition.Artifact do
  @moduledoc "Prepares a restricted artifact in a disposable BEAM and verifies the complete loaded revision."

  alias Minga.Extension.{ArtifactInventory, IsolatedCompiler}
  alias Minga.LiveDefinition.Source

  @imports [
    {Enum, :all?, 2},
    {Enum, :filter, 2},
    {Enum, :find, 2},
    {Enum, :map, 2},
    {Enum, :with_index, 1},
    {String, :contains?, 2},
    {String, :split, 3},
    {:erlang, :error, 1},
    {:erlang, :get_module_info, 1},
    {:erlang, :get_module_info, 2}
  ]
  @limits [
    max_artifacts: 16,
    max_artifact_bytes: 256 * 1024,
    max_total_bytes: 1024 * 1024,
    max_atoms_per_artifact: 512,
    max_total_atoms: 2048
  ]
  @max_input_bytes 256 * 1024
  @max_result_bytes 128 * 1024
  @max_rows 1_000

  @enforce_keys [:entry, :revision, :modules]
  defstruct @enforce_keys

  @typep module_artifact :: {module(), binary(), binary()}
  @type t :: %__MODULE__{
          entry: {module(), atom()},
          revision: binary(),
          modules: [module_artifact()]
        }

  @doc "Compiles the already authorized exact source into an inert inventory in private staging."
  @spec prepare(Source.frozen()) :: {:ok, t()} | {:error, term()}
  def prepare(%{declaration: declaration} = frozen) do
    with :ok <- Source.eligible(frozen),
         {:ok, staging} <- create_staging() do
      try do
        with {:ok, paths} <- write_files(staging, frozen.bytes),
             output = Path.join(staging, "beams"),
             :ok <- File.mkdir(output),
             {:ok, report} <- IsolatedCompiler.compile(paths, output),
             :ok <- verify_module_report(report, declaration),
             {:ok, inventory} <-
               ArtifactInventory.validate_staging(output, declaration.modules, @limits) do
          try do
            authenticate(inventory, frozen)
          after
            ArtifactInventory.cleanup(inventory)
          end
        end
      after
        File.rm_rf(staging)
      end
    end
  end

  @doc "Checks that the code server contains only this unit's expected inventory before mutation."
  @spec replaceable?(t(), t() | nil) :: :ok | {:error, term()}
  def replaceable?(%__MODULE__{modules: modules}, known) do
    expected =
      if known,
        do: Map.new(known.modules, fn {module, _bytes, fingerprint} -> {module, fingerprint} end),
        else: %{}

    Enum.reduce_while(modules, :ok, fn {module, _bytes, _fingerprint}, :ok ->
      beam = String.to_charlist(Atom.to_string(module) <> ".beam")

      result = check_loaded(module, :code.where_is_file(beam), Map.fetch(expected, module))

      if result == :ok, do: {:cont, :ok}, else: {:halt, {:error, {:module_collision, module}}}
    end)
  rescue
    ArgumentError -> {:error, :unverified_loaded_inventory}
  end

  defp check_loaded(module, :non_existing, :error) do
    if :code.is_loaded(module) == false, do: :ok, else: :collision
  end

  defp check_loaded(module, :non_existing, {:ok, fingerprint}) do
    if :code.is_loaded(module) == {:file, ~c"minga-live-definition"} and
         :erlang.get_module_info(module, :md5) == fingerprint,
       do: :ok,
       else: :collision
  end

  defp check_loaded(_module, _path, _fingerprint), do: :collision

  @doc "Batch loads the prepared modules. A busy old version fails without forced purge."
  @spec install(t()) :: :ok | {:error, term()}
  def install(%__MODULE__{} = artifact) do
    with :ok <- clear_old_code(artifact),
         :ok <- :code.atomic_load(load_entries(artifact)) do
      if loaded?(artifact), do: :ok, else: {:error, :unverified_loaded_inventory}
    end
  end

  @doc "Checks every admitted module against its independently retained fingerprints."
  @spec loaded?(t()) :: boolean()
  def loaded?(%__MODULE__{modules: modules}) do
    Enum.all?(modules, fn {module, _bytecode, md5} ->
      :code.is_loaded(module) != false and :erlang.get_module_info(module, :md5) == md5
    end)
  rescue
    ArgumentError -> false
  end

  @doc "Runs a check on plain snapshot text and admits only the bounded output shape."
  @spec invoke(t(), String.t()) :: {:ok, String.t(), [map()]} | {:error, atom()}
  def invoke(%__MODULE__{entry: {module, function}}, text)
      when is_binary(text) and byte_size(text) <= @max_input_bytes do
    case apply(module, function, [text]) do
      {:ok, title, rows} = result when is_binary(title) and is_list(rows) ->
        if length(rows) <= @max_rows and :erlang.external_size(result) <= @max_result_bytes,
          do: result,
          else: {:error, :result_too_large}

      {:error, reason} when reason in [:unsupported_input, :check_failed] ->
        {:error, reason}

      _other ->
        {:error, :invalid_result}
    end
  rescue
    _error -> {:error, :check_failed}
  end

  def invoke(%__MODULE__{}, _text), do: {:error, :input_too_large}

  defp create_staging do
    suffix = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    dir = Path.join(System.tmp_dir!(), "minga-live-definition-#{suffix}")

    case File.mkdir(dir) do
      :ok ->
        case File.chmod(dir, 0o700) do
          :ok ->
            {:ok, dir}

          {:error, _reason} = error ->
            File.rmdir(dir)
            error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp write_files(staging, files) do
    files
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {{_path, bytes}, index}, {:ok, paths} ->
      path = Path.join(staging, "#{index}.ex")

      case File.write(path, bytes, [:exclusive, :binary]) do
        :ok -> {:cont, {:ok, [path | paths]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp verify_module_report(report, declaration) do
    if Enum.sort(report.expected_modules) == declaration.modules,
      do: :ok,
      else: {:error, :compiler_inventory_mismatch}
  end

  defp authenticate(inventory, %{declaration: %{entry: entry}, revision: revision}) do
    modules = MapSet.new(inventory.artifacts, & &1.module)

    with {:ok, artifacts, exports} <- artifact_metadata(inventory.artifacts, modules),
         {:ok, entry} <- exported_entry(exports, entry) do
      {:ok, %__MODULE__{entry: entry, revision: revision, modules: artifacts}}
    end
  end

  defp artifact_metadata(artifacts, modules) do
    Enum.reduce_while(artifacts, {:ok, [], %{}}, fn artifact, {:ok, loaded, exports} ->
      case check_artifact(artifact, modules) do
        {:ok, entry, functions} ->
          {:cont,
           {:ok, [entry | loaded],
            Map.put(exports, artifact.module_name, {artifact.module, functions})}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp check_artifact(%{module: module, bytecode: bytes}, modules) do
    with {:ok, {^module, [imports: imports, exports: exports]}} <-
           :beam_lib.chunks(bytes, [:imports, :exports]),
         {:ok, {^module, md5}} <- :beam_lib.md5(bytes) do
      if Enum.all?(imports, &allowed_import?(&1, modules)),
        do: {:ok, {module, bytes, md5}, exports},
        else: {:error, {:unverified_artifact, module}}
    else
      _other -> {:error, {:unverified_artifact, module}}
    end
  end

  defp allowed_import?({module, function, arity}, modules) do
    {module, function, arity} in @imports or MapSet.member?(modules, module)
  end

  defp exported_entry(exports, {module_name, function_name, arity}) do
    {module, functions} = Map.fetch!(exports, module_name)

    case Enum.find(functions, fn {name, args} ->
           Atom.to_string(name) == function_name and args == arity
         end) do
      {function, ^arity} -> {:ok, {module, function}}
      nil -> {:error, :missing_entry_point}
    end
  end

  defp clear_old_code(artifact) do
    Enum.reduce_while(artifact.modules, :ok, fn {module, _bytes, _md5}, :ok ->
      if :code.soft_purge(module), do: {:cont, :ok}, else: {:halt, {:error, {:busy, module}}}
    end)
  end

  defp load_entries(artifact) do
    Enum.map(artifact.modules, fn {module, bytes, _md5} ->
      {module, ~c"minga-live-definition", bytes}
    end)
  end
end
