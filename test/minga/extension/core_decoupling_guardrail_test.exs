defmodule Minga.Extension.CoreDecouplingGuardrailTest do
  @moduledoc "Guards the runtime boundary between editor core and GitExtended."

  use ExUnit.Case, async: true

  @core_files Path.wildcard("lib/**/*.ex") ++
                Path.wildcard("sdk/lib/**/*.ex")
  @registry_key_allowlist [
    "lib/minga/config/onboarding_extensions.ex",
    "lib/minga_editor/startup.ex"
  ]
  @concrete_namespace "MingaGitExtended"
  @extension_registry_key :minga_git_extended
  @removed_socket_modules [
    MingaEditor.Extension.GitStatus,
    MingaEditor.Extension.GitDiff,
    MingaEditor.Extension.GitDiff.Decoration,
    MingaEditor.Extension.GitDiff.View,
    MingaEditor.Extension.GitFeedback,
    MingaEditor.Extension.RepositoryJob,
    MingaEditor.GitStatus.Panel,
    MingaEditor.GitStatus.CleanTree,
    MingaEditor.GitStatus.TUIState,
    MingaEditor.Commands.GitStatus,
    MingaEditor.Input.GitStatus,
    Minga.Keymap.Scope.GitStatus,
    MingaEditor.State.Git,
    MingaEditor.Shell.Traditional.GitToast,
    MingaEditor.Shell.Traditional.GitToastWorkflow,
    MingaEditor.UI.Prompt.GitDiscardConfirm,
    MingaEditor.Effects.GitMutation,
    MingaEditor.Effects.GitMutationAdmission,
    MingaEditor.Effects.GitMutationResult,
    MingaEditor.GitRepositoryIdentity,
    MingaEditor.GitRepositoryResolver,
    Minga.RenderModel.UI.GitStatus,
    MingaEditor.RenderModel.UI.GitStatusBuilder,
    Minga.Frontend.Adapter.GUI.GitStatusEncoder
  ]

  @typep candidate_patterns :: {:binary.cp(), :binary.cp(), [{String.t(), String.t()}]}

  setup_all do
    socket_endings =
      for module <- @removed_socket_modules do
        [last, previous | _] = module |> Module.split() |> Enum.reverse()
        {previous, last}
      end

    # Quoted names can spell ASCII identifiers through hex, Unicode, identity escapes, or line continuations.
    # A short control escape like \n cannot supply an identifier byte.
    identifier_bytes = Enum.concat([?a..?z, ?A..?Z, ?0..?9, [?_]])

    escapes =
      for byte <- identifier_bytes,
          escape = <<?\\, byte>>,
          byte in [?x, ?u] or Macro.unescape_string(escape) == <<byte>>,
          do: escape

    direct =
      :binary.compile_pattern([
        @concrete_namespace,
        Atom.to_string(@extension_registry_key),
        "\\\n",
        "\\\r\n" | escapes
      ])

    suffixes = :binary.compile_pattern(Enum.map(socket_endings, &elem(&1, 1)))

    %{candidate_pattern: {direct, suffixes, socket_endings}}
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
    # MingaGitExtended.Feature and MingaEditor.Extension.GitStatus
    "MingaGitExtended.Feature"
    "MingaEditor.Extension.GitStatus"
    '''

    assert [] = collect_violations(source, "fixture.ex", pattern)

    for {escaped_only, kind} <- [
          {~S(:"Elixir.MingaGitExten\x64ed.Feature"), :concrete_extension_namespace},
          {~S(:"minga_\git_extended"), :extension_registry_key},
          {~S(["minga_git_exten\u0064ed": true]), :extension_registry_key},
          {":\"minga_git_exten\\\nded\"", :extension_registry_key},
          {":\"minga_git_exten\\\r\nded\"", :extension_registry_key},
          {"receiver. # gap\n  \"minga_git_exten\\x64ed\"()", :extension_registry_key},
          {~S|"prefix #{:"minga_git_exten\x64ed"}"|, :extension_registry_key},
          {~S(:"Elixir.MingaEditor.Extension.Git\u{53}tatus"),
           {:removed_git_status_socket, MingaEditor.Extension.GitStatus}}
        ] do
      assert [{"fixture.ex", 0, ^kind}] = collect_violations(escaped_only, "fixture.ex", pattern)
    end
  end

  test "checks removed modules in split aliases and quoted atoms", %{candidate_pattern: pattern} do
    source = "alias MingaEditor.Extension.\n  GitStatus"
    kind = {:removed_git_status_socket, MingaEditor.Extension.GitStatus}

    for spelling <- [
          source,
          "alias Elixir.MingaEditor.\n  Extension. # gap\n  GitStatus",
          ~S(:"Elixir.MingaEditor.Extension.GitStatus")
        ] do
      assert [{"fixture.ex", _line, ^kind}] = collect_violations(spelling, "fixture.ex", pattern)
    end

    assert [{"lib/minga/render_model/ui/git_status.ex", _line, ^kind}] =
             collect_violations(source, "lib/minga/render_model/ui/git_status.ex", pattern)
  end

  @spec collect_violations(String.t(), String.t(), candidate_patterns()) :: [tuple()]
  defp collect_violations(source, file, {direct, suffixes, socket_endings}) do
    if :binary.match(source, direct) != :nomatch or
         socket_candidate?(source, suffixes, socket_endings) do
      collect_ast_violations(Code.string_to_quoted!(source, file: file), file)
    else
      []
    end
  end

  @spec socket_candidate?(String.t(), :binary.cp(), [{String.t(), String.t()}]) :: boolean()
  defp socket_candidate?(source, suffixes, socket_endings) do
    # Unescaped names must contain both segments of the same module. Search separately
    # so whitespace and comments between alias segments do not hide a reference.
    :binary.match(source, suffixes) != :nomatch and
      Enum.any?(socket_endings, fn {previous, last} ->
        :binary.match(source, last) != :nomatch and :binary.match(source, previous) != :nomatch
      end)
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

      {:__aliases__, meta, parts} = node, acc ->
        line = Keyword.get(meta, :line, 0)

        cond do
          concrete_extension_term?(node) ->
            [{file, line, :concrete_extension_namespace} | acc]

          Enum.all?(parts, &is_atom/1) ->
            collect_socket_violation(Module.concat(parts), file, line, acc)

          true ->
            acc
        end

      @extension_registry_key, acc when not permit_registry_key? ->
        [{file, 0, :extension_registry_key} | acc]

      atom, acc when is_atom(atom) ->
        if concrete_namespace?(atom),
          do: [{file, 0, :concrete_extension_namespace} | acc],
          else: collect_socket_violation(atom, file, 0, acc)

      _node, acc ->
        acc
    end)
    |> Enum.uniq()
  end

  @spec collect_socket_violation(atom(), String.t(), non_neg_integer(), [tuple()]) :: [tuple()]
  defp collect_socket_violation(module, file, line, acc) when module in @removed_socket_modules,
    do: [{file, line, {:removed_git_status_socket, module}} | acc]

  defp collect_socket_violation(_module, _file, _line, acc), do: acc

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
      "#{file}:#{line}: #{inspect(kind)}"
    end)
  end
end
