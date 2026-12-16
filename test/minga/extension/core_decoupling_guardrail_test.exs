defmodule Minga.Extension.CoreDecouplingGuardrailTest do
  @moduledoc "Guards the runtime boundary between editor core and GitExtended."

  use ExUnit.Case, async: true

  @core_files Path.wildcard("lib/**/*.ex") ++ Path.wildcard("sdk/lib/declarations/**/*.ex")
  @registry_key_allowlist [
    "lib/minga_editor/startup.ex"
  ]
  @concrete_namespace "MingaGitExtended"
  @extension_registry_key :minga_git_extended

  # Any unquoted alias or atom matching the ASCII target names contains those bytes verbatim.
  # Quoted atoms (`:"..."`, `:'...'`) and quoted keyword keys (`"...":`, `'...':`) can use escapes,
  # so any file containing those delimiters is always parsed with `Code.string_to_quoted!/2`.
  @prefilter_needles [
    @concrete_namespace,
    Atom.to_string(@extension_registry_key),
    ":\"",
    ":'",
    "\":",
    "':"
  ]

  for {files, batch} <- @core_files |> Enum.sort() |> Enum.chunk_every(160) |> Enum.with_index(1) do
    test "core respects GitExtended boundaries in source batch #{batch}" do
      violations = Enum.flat_map(unquote(files), &scan_source(File.read!(&1), &1))
      assert violations == [], format_violations(violations)
    end
  end

  test "prefilter preserves AST detection for escaped quoted atoms and keyword keys" do
    samples = [
      ~S[defmodule Probe do def f, do: :"Elixir.\x4dingaGitExtended" end],
      ~S[defmodule Probe do def f, do: :'Elixir.\x4dingaGitExtended' end],
      ~S[defmodule Probe do def f, do: :"minga_git_\x65xtended" end],
      ~S(defmodule Probe do def f, do: ["minga_git_\x65xtended": true] end),
      ~S[defmodule Probe do def f, do: MingaGitExtended.Foo end]
    ]

    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      for source <- samples do
        assert scan_source(source, "lib/probe.ex") ==
                 scan_source_unconditional(source, "lib/probe.ex")

        assert scan_source(source, "lib/probe.ex") != []
      end
    end)
  end

  @spec scan_source(String.t(), String.t()) :: [tuple()]
  defp scan_source(source, file) do
    if String.contains?(source, @prefilter_needles) do
      scan_source_unconditional(source, file)
    else
      []
    end
  end

  @spec scan_source_unconditional(String.t(), String.t()) :: [tuple()]
  defp scan_source_unconditional(source, file) do
    ast = Code.string_to_quoted!(source, file: file, columns: true)
    namespace = collect_namespace_violations(ast, file)

    if file in @registry_key_allowlist do
      namespace
    else
      namespace ++ collect_registry_key_violations(ast, file)
    end
  end

  @spec collect_namespace_violations(Macro.t(), String.t()) :: [tuple()]
  defp collect_namespace_violations(ast, file) do
    {_ast, violations} =
      Macro.prewalk(ast, [], fn
        {{:., _, [receiver, function]}, meta, arguments} = node, acc
        when function in [:ensure_loaded?, :function_exported?] ->
          violation =
            if concrete_extension_term?(receiver) or
                 Enum.any?(arguments, &concrete_extension_term?/1) do
              [{file, Keyword.get(meta, :line, 0), :optional_extension_probe}]
            else
              []
            end

          {node, violation ++ acc}

        {:__aliases__, meta, parts} = node, acc ->
          violation =
            if Enum.all?(parts, &is_atom/1) and concrete_namespace?(Module.concat(parts)) do
              [{file, Keyword.get(meta, :line, 0), :concrete_extension_namespace}]
            else
              []
            end

          {node, violation ++ acc}

        atom, acc when is_atom(atom) ->
          violation =
            if concrete_namespace?(atom),
              do: [{file, 0, :concrete_extension_namespace}],
              else: []

          {atom, violation ++ acc}

        node, acc ->
          {node, acc}
      end)

    Enum.uniq(violations)
  end

  @spec collect_registry_key_violations(Macro.t(), String.t()) :: [tuple()]
  defp collect_registry_key_violations(ast, file) do
    {_ast, violations} =
      Macro.prewalk(ast, [], fn
        @extension_registry_key = node, acc ->
          {node, [{file, 0, :extension_registry_key} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.uniq(violations)
  end

  @spec concrete_extension_term?(Macro.t()) :: boolean()
  defp concrete_extension_term?({:__aliases__, _meta, parts}) do
    Enum.all?(parts, &is_atom/1) and concrete_namespace?(Module.concat(parts))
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
