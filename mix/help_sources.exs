defmodule Minga.Mix.HelpSources do
  @moduledoc false

  @sdk_source_prefix "MINGA_SDK_HELP_SOURCE="

  @type source :: %{
          name: String.t(),
          version: String.t(),
          root: Path.t(),
          ebin: Path.t(),
          extras: list(),
          modules: [Path.t()]
        }

  @spec collect!(Path.t(), Path.t(), String.t(), keyword()) :: [source()]
  def collect!(root, ebin, version, docs) do
    host = discover!("minga", version, root, ebin, docs)
    [host, sdk_source!(root)]
  end

  # Invoked in the standalone SDK Mix VM after compilation. The SDK and host
  # intentionally use the same names; loading SDK modules into Mix's host VM
  # would replace runtime implementations.
  @spec emit_sdk!() :: :ok
  def emit_sdk! do
    config = Mix.Project.config()
    docs = Keyword.fetch!(config, :docs)
    docs = if is_function(docs, 0), do: docs.(), else: docs

    source =
      discover!(
        "minga_sdk",
        Keyword.fetch!(config, :version),
        File.cwd!(),
        Mix.Project.compile_path(),
        docs
      )

    IO.puts(@sdk_source_prefix <> Base.encode64(:erlang.term_to_binary(source)))
  end

  @spec sdk_source!(Path.t()) :: source()
  defp sdk_source!(root) do
    build_path = Path.expand("minga-sdk-help", Mix.Project.build_path())
    args = ["run", "--no-start", "-r", __ENV__.file, "-e", "Minga.Mix.HelpSources.emit_sdk!()"]

    case System.cmd("mix", args,
           cd: Path.join(root, "sdk"),
           env: [{"MIX_ENV", "prod"}, {"MIX_BUILD_PATH", build_path}],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        Enum.find_value(String.split(output, "\n"), fn
          @sdk_source_prefix <> encoded ->
            encoded |> Base.decode64!() |> :erlang.binary_to_term()

          _ ->
            nil
        end) || Mix.raise("SDK build did not report its Help inputs:\n#{output}")

      {output, _status} ->
        Mix.raise("Could not compile the standalone SDK Help inputs:\n#{output}")
    end
  end

  @spec discover!(String.t(), String.t(), Path.t(), Path.t(), keyword()) :: source()
  def discover!(name, version, root, ebin, docs) do
    ebin = Path.expand(ebin)
    filter = module_filter(Keyword.get(docs, :filter_modules))

    modules =
      for beam <- Path.wildcard(Path.join(ebin, "*.beam")), published?(beam, filter), do: beam

    if modules == [], do: Mix.raise("No unstripped #{name} documentation found in #{ebin}")

    %{
      name: name,
      version: version,
      root: root,
      ebin: ebin,
      extras: Keyword.get(docs, :extras, []),
      modules: modules
    }
  end

  @spec module_filter(nil | String.t() | Regex.t() | (module(), map() -> boolean())) ::
          (module(), map() -> boolean())
  defp module_filter(nil), do: fn _module, _metadata -> true end
  defp module_filter(pattern) when is_binary(pattern), do: module_filter(Regex.compile!(pattern))

  defp module_filter(%Regex{} = regex) do
    fn module, _ -> Regex.match?(regex, Atom.to_string(module)) end
  end

  defp module_filter(filter) when is_function(filter, 2), do: filter

  @spec published?(Path.t(), (module(), map() -> boolean())) :: boolean()
  defp published?(beam, filter) do
    # Match ExDoc's module selection without loading modules. Protocol
    # implementations and modules with hidden/no Docs chunks are not pages.
    case :beam_lib.chunks(String.to_charlist(beam), [~c"Docs", :exports]) do
      {:ok, {module, [{~c"Docs", docs}, {:exports, exports}]}} ->
        case :erlang.binary_to_term(docs) do
          {:docs_v1, _, :elixir, _, doc, metadata, _} when doc != :hidden ->
            not Keyword.has_key?(exports, :__impl__) and filter.(module, metadata)

          {:docs_v1, _, :elixir, _, :hidden, _, _} ->
            false

          _ ->
            Mix.raise("Invalid documentation chunk in #{beam}")
        end

      {:error, :beam_lib, {:missing_chunk, _, ~c"Docs"}} ->
        false

      {:error, :beam_lib, reason} ->
        Mix.raise("Could not read Help source #{beam}: #{inspect(reason)}")
    end
  end
end
