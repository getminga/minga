defmodule Minga.Extension.CoreDecouplingGuardrailTest do
  @moduledoc "Guards the runtime boundary between editor core and GitExtended."

  use ExUnit.Case, async: true

  @core_files Path.wildcard("lib/**/*.ex") ++ Path.wildcard("sdk/lib/declarations/**/*.ex")
  @registry_key_allowlist [
    "lib/minga/config/onboarding_extensions.ex",
    "lib/minga_editor/startup.ex"
  ]
  @concrete_namespace "MingaGitExtended"
  @extension_registry_key :minga_git_extended

  setup_all do
    # Quoted atoms can spell either name using escapes instead of literal bytes.
    pattern =
      :binary.compile_pattern([
        @concrete_namespace,
        Atom.to_string(@extension_registry_key),
        "\\"
      ])

    %{candidate_pattern: pattern}
  end

  for {files, batch} <- @core_files |> Enum.sort() |> Enum.chunk_every(160) |> Enum.with_index(1) do
    test "core respects GitExtended boundaries in source batch #{batch}", %{
      candidate_pattern: pattern
    } do
      violations =
        Enum.flat_map(unquote(files), fn file ->
          collect_violations(File.read!(file), file, pattern)
        end)

      assert violations == [], format_violations(violations)
    end
  end

  test "checks escaped atoms without treating comments or strings as aliases", %{
    candidate_pattern: pattern
  } do
    source = ~S'''
    # MingaGitExtended.Feature
    "MingaGitExtended.Feature"
    '''

    assert [] = collect_violations(source, "fixture.ex", pattern)

    for {escaped_only, kind} <- [
          {~S(:"Elixir.MingaGitExten\x64ed.Feature"), :concrete_extension_namespace},
          {~S(:"minga_git_exten\x64ed"), :extension_registry_key}
        ] do
      assert [{"fixture.ex", 0, ^kind}] = collect_violations(escaped_only, "fixture.ex", pattern)
    end
  end

  @spec collect_violations(String.t(), String.t(), :binary.cp()) :: [tuple()]
  defp collect_violations(source, file, pattern) do
    if :binary.match(source, pattern) == :nomatch do
      []
    else
      collect_ast_violations(Code.string_to_quoted!(source, file: file), file)
    end
  end

  @spec collect_ast_violations(Macro.t(), String.t()) :: [tuple()]
  defp collect_ast_violations(ast, file) do
    permit_registry_key? = file in @registry_key_allowlist

    ast
    |> Macro.prewalker()
    |> Enum.reduce([], fn
      {{:., _, [receiver, function]}, meta, arguments}, acc
      when function in [:ensure_loaded?, :function_exported?] ->
        if concrete_extension_term?(receiver) or Enum.any?(arguments, &concrete_extension_term?/1),
          do: [{file, Keyword.get(meta, :line, 0), :optional_extension_probe} | acc],
          else: acc

      {:__aliases__, meta, _parts} = node, acc ->
        if concrete_extension_term?(node),
          do: [{file, Keyword.get(meta, :line, 0), :concrete_extension_namespace} | acc],
          else: acc

      @extension_registry_key, acc when not permit_registry_key? ->
        [{file, 0, :extension_registry_key} | acc]

      atom, acc when is_atom(atom) ->
        if concrete_namespace?(atom),
          do: [{file, 0, :concrete_extension_namespace} | acc],
          else: acc

      _node, acc ->
        acc
    end)
    |> Enum.uniq()
  end

  @spec concrete_extension_term?(Macro.t()) :: boolean()
  defp concrete_extension_term?({:__aliases__, _meta, parts}) do
    Enum.all?(parts, &is_atom/1) and Enum.any?(parts, &concrete_namespace?/1)
  end

  defp concrete_extension_term?(atom) when is_atom(atom), do: concrete_namespace?(atom)
  defp concrete_extension_term?(_term), do: false

  @spec concrete_namespace?(atom()) :: boolean()
  defp concrete_namespace?(module) when is_atom(module) do
    module
    |> Atom.to_string()
    |> String.contains?(@concrete_namespace)
  end

  @spec format_violations([tuple()]) :: String.t()
  defp format_violations(violations) do
    Enum.map_join(violations, "\n", fn {file, line, kind} ->
      "#{file}:#{line}: #{kind}"
    end)
  end
end
