defmodule Minga.Extension.CoreDecouplingGuardrailTest do
  @moduledoc "Guards the runtime boundary between editor core and GitExtended."

  use ExUnit.Case, async: true

  @core_files Path.wildcard("lib/**/*.ex") ++
                Path.wildcard("sdk/lib/**/*.ex")
  @registry_key_allowlist [
    "lib/minga/config/onboarding_extensions.ex",
    "lib/minga_editor/startup.ex"
  ]
  # Golden parity oracle kept only until Wave 2 retires `gui_git_status` (0x85) from the protocol schema.
  @golden_oracle_allowlist [
    "lib/minga/render_model/ui/git_status.ex",
    "lib/minga_editor/render_model/ui/git_status_builder.ex",
    "lib/minga/frontend/adapter/gui/git_status_encoder.ex"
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

  for {files, batch} <- @core_files |> Enum.sort() |> Enum.chunk_every(160) |> Enum.with_index(1) do
    test "core respects GitExtended boundaries in source batch #{batch}" do
      violations =
        Enum.flat_map(unquote(files), fn file ->
          ast = file |> File.read!() |> Code.string_to_quoted!(file: file, columns: true)
          namespace = collect_namespace_violations(ast, file)

          registry_violations =
            if file in @registry_key_allowlist do
              []
            else
              collect_registry_key_violations(ast, file)
            end

          socket_violations =
            if file in @golden_oracle_allowlist do
              []
            else
              collect_removed_socket_violations(ast, file)
            end

          namespace ++ registry_violations ++ socket_violations
        end)

      assert violations == [], format_violations(violations)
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

  @spec collect_removed_socket_violations(Macro.t(), String.t()) :: [tuple()]
  defp collect_removed_socket_violations(ast, file) do
    {_ast, violations} =
      Macro.prewalk(ast, [], fn
        {:__aliases__, meta, parts} = node, acc ->
          violation =
            if Enum.all?(parts, &is_atom/1) and removed_socket_module?(Module.concat(parts)) do
              [
                {file, Keyword.get(meta, :line, 0),
                 {:removed_git_status_socket, Module.concat(parts)}}
              ]
            else
              []
            end

          {node, violation ++ acc}

        atom, acc when is_atom(atom) ->
          violation =
            if removed_socket_module?(atom),
              do: [{file, 0, {:removed_git_status_socket, atom}}],
              else: []

          {atom, violation ++ acc}

        node, acc ->
          {node, acc}
      end)

    Enum.uniq(violations)
  end

  @spec removed_socket_module?(atom()) :: boolean()
  defp removed_socket_module?(module) when is_atom(module), do: module in @removed_socket_modules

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
      "#{file}:#{line}: #{inspect(kind)}"
    end)
  end
end
