for path <- Path.wildcard("credo/checks/*.exs"), do: Code.require_file(path)
Code.require_file("mix/protocol_generator.ex")

defmodule Minga.Docs.AgentsMdTest do
  @moduledoc "Checks that the agent guides point at repository paths and loadable layer entry points."

  use ExUnit.Case, async: true

  @root Path.expand("../../..", __DIR__)
  # AGENTS.md points at the detailed guides under docs/agents/, which hold the tables checked below.
  @guides ["AGENTS.md", "macos/AGENTS.md"] ++
            (@root
             |> Path.join("docs/agents/*.md")
             |> Path.wildcard()
             |> Enum.map(&Path.relative_to(&1, @root)))
  @code_organization "docs/agents/code-organization.md"
  @elixir_style "docs/agents/elixir-style.md"
  @repo_prefix ~r/^(lib|test|docs|macos|go|rust|zig|scripts|credo|config|mix|extensions)\//
  @module_name ~r/^Minga(?:Editor|Agent)?(?:\.[A-Z][A-Za-z0-9]*)*$/

  # Some generated sources are gitignored, so a fresh checkout has no such file until `mix codegen` runs.
  # A guide may still name them: the committed generator declares every path it writes.
  @generated_paths Minga.Mix.ProtocolGenerator.generated_paths()

  # Local build output is gitignored, and only a local build (Xcode on a Mac, Cargo for Rust) creates it.
  # A fresh or Elixir-only checkout never has it, but a guide may still name it.
  @local_build_output ["macos/DerivedData", "rust/target"]

  for guide <- @guides do
    @guide guide

    test "#{guide} names existing repository paths" do
      missing =
        @root
        |> Path.join(@guide)
        |> File.read!()
        |> backticked_tokens()
        |> Enum.filter(&Regex.match?(@repo_prefix, &1))
        |> Enum.map(&normalize_path/1)
        |> Enum.uniq()
        |> Enum.reject(&path_exists?/1)

      assert missing == [], "#{@guide} names missing paths:\n#{Enum.join(missing, "\n")}"
    end
  end

  test "every local build output a guide may name is gitignored" do
    ignored = File.read!(Path.join(@root, ".gitignore"))

    for directory <- @local_build_output do
      assert ignored =~ directory <> "/",
             "#{directory} is not gitignored, so a guide naming it must name a real path"
    end
  end

  test "the layer tables name loadable entry-point modules" do
    missing =
      @root
      |> Path.join(@code_organization)
      |> File.read!()
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "|"))
      |> Enum.flat_map(fn row ->
        row |> String.split("|") |> Enum.at(2, "") |> backticked_tokens()
      end)
      |> Enum.filter(&Regex.match?(@module_name, &1))
      |> Enum.reject(&module_exists?/1)

    assert missing == [],
           "#{@code_organization} names missing entry points: #{Enum.join(missing, ", ")}"
  end

  test "the guide lists every registered custom check with a unique ID" do
    {config, _bindings} = Code.eval_file(Path.join(@root, ".credo.exs"))

    registered =
      config.configs
      |> hd()
      |> get_in([:checks, :enabled])
      |> Enum.filter(fn {check, params} ->
        params != false and String.starts_with?(Atom.to_string(check), "Elixir.Minga.Credo.")
      end)
      |> Enum.map(fn {check, _params} -> {List.last(Module.split(check)), check.id()} end)

    documented =
      ~r/^\| `([A-Za-z]+Check)` \| (EX\d+) \|/m
      |> Regex.scan(File.read!(Path.join(@root, @elixir_style)), capture: :all_but_first)
      |> Enum.map(&List.to_tuple/1)

    assert Enum.sort(documented) == Enum.sort(registered)
    ids = Enum.map(registered, &elem(&1, 1))
    assert Enum.uniq(ids) == ids, "Custom Credo check IDs must not collide"
  end

  defp backticked_tokens(text) do
    ~r/(?<!`)`([^`\n]+)`(?!`)/
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
  end

  defp normalize_path(token) do
    token
    |> String.split(~r/\s+#|#(?=[a-zA-Z])/, parts: 2)
    |> hd()
    |> String.split()
    |> hd()
    |> String.replace(~r/:\d+(?:-\d+)?$/, "")
    |> String.trim()
    |> String.trim_trailing("/")
  end

  defp path_exists?(path), do: on_disk?(path) or generated?(path) or local_build_output?(path)

  defp local_build_output?(path),
    do: Enum.any?(@local_build_output, &(path == &1 or String.starts_with?(path, &1 <> "/")))

  defp on_disk?(path) do
    absolute = Path.join(@root, path)

    if String.contains?(path, "*") do
      Path.wildcard(absolute) != []
    else
      File.exists?(absolute)
    end
  end

  # `*` stays within one path segment.
  defp generated?(path) do
    pattern =
      path
      |> String.split("*")
      |> Enum.map_join("[^/]*", &Regex.escape/1)
      |> then(&Regex.compile!("^" <> &1 <> "$"))

    Enum.any?(@generated_paths, &Regex.match?(pattern, &1))
  end

  defp module_exists?(name) do
    name
    |> then(&String.to_existing_atom("Elixir." <> &1))
    |> Code.ensure_loaded?()
  rescue
    ArgumentError -> false
  end
end
