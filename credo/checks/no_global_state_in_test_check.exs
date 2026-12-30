defmodule Minga.Credo.NoGlobalStateInTestCheck do
  @moduledoc """
  Flags global-state mutations and shared config owner calls in tests.

  Tests that mutate Application env, system env, persistent terms,
  or the process registry create ordering-dependent failures and prevent safe
  parallelism. Isolate the state instead: inject it as a parameter, use
  `start_supervised!` with a unique name, or use a test-local ETS table.

  ETS mutations are flagged only when the first argument is a literal atom
  (a named global table). Variable references are assumed to be test-local
  tables created with `:ets.new` and a unique name per test.

  Config owner checks resolve lexical aliases and match direct remote calls by
  arity. An explicit owner is reported only if it is a known default. This is
  not a check for access through helpers or dynamically selected owners. Language and recipe registries are outside this audit.
  """

  @baseline_path Path.join(__DIR__, "no_global_state_in_test_baseline.tsv")
  @external_resource @baseline_path
  @baseline @baseline_path
            |> File.stream!()
            |> Stream.map(&String.trim/1)
            |> Stream.reject(&(&1 == "" or String.starts_with?(&1, "#")))
            |> Enum.reduce(%{}, fn line, files ->
              [filename, trigger, count] = String.split(line, "\t", parts: 3)

              Map.update(files, filename, %{trigger => String.to_integer(count)}, fn triggers ->
                Map.update(
                  triggers,
                  trigger,
                  String.to_integer(count),
                  &(&1 + String.to_integer(count))
                )
              end)
            end)

  use Credo.Check,
    id: "EX9011",
    base_priority: :high,
    category: :warning,
    param_defaults: [legacy: @baseline, config_owners: false],
    explanations: [
      check: """
      Global-state mutations and shared config reads cause intermittent
      failures that depend on test execution order. Isolate the state source:
      pass it as a parameter, use `start_supervised!` with a unique name, or
      use a test-local ETS table.
      """
    ]

  @global_state_calls [
    {[:Application], :put_env, "Application.put_env"},
    {[:Application], :delete_env, "Application.delete_env"},
    {[:System], :put_env, "System.put_env"},
    {[:System], :delete_env, "System.delete_env"},
    {[:persistent_term], :put, ":persistent_term.put"},
    {[:persistent_term], :erase, ":persistent_term.erase"},
    {[:Process], :register, "Process.register"},
    {[:EventBus], :broadcast, "EventBus.broadcast"},
    {[:Minga, :EventBus], :broadcast, "Minga.EventBus.broadcast"}
  ]

  @ets_mutation_funcs ~w(insert delete delete_object delete_all_objects)a

  # Optional-owner entries list the explicit arity and also match the shorter
  # default form. Required-owner entries only match the exact arity.
  @config_owners %{
    Minga.Config.Loader => [
      named: [start_link: 1],
      optional_first: [
        pending_installs: 1,
        background_publication: 1,
        start_without_publication: 1,
        config_path: 1,
        load_error: 1,
        config_eval_error: 1,
        config_eval_failure: 1,
        migration_notices: 1,
        agent_model_source: 1,
        loaded_modules: 1,
        modules_errors: 1,
        project_config_error: 1,
        gui_settings_path: 1,
        gui_settings_error: 1,
        after_error: 1,
        lsp_settings: 1,
        reload: 1,
        command_generation: 1,
        pending_restart_reason: 1,
        project_config: 1,
        project_directory: 1
      ],
      first: [reload: 2, reload_outcome: 2, reload_outcome: 3, pending_restart_reason: 2],
      optional_last: [start_publications: 3],
      shared: [background_pending: 0, between_reloads: 1]
    ],
    Minga.Config.Options => [
      named: [start_link: 1],
      optional_first: [
        register_extension_schema: 4,
        get_extension_option: 3,
        set_extension_option: 4,
        set_extension_option_for_filetype: 5,
        get_extension_option_for_filetype: 4,
        extension_schema: 2,
        extension_option_description: 3,
        set: 3,
        set_unchecked: 3,
        mark_explicit: 2,
        explicitly_set?: 2,
        get: 2,
        get_for_filetype: 3,
        set_for_filetype: 4,
        all: 1,
        changed_since?: 3,
        read_versioned: 2,
        validate_version: 2,
        reset: 1,
        reset_for_reload: 1,
        publish_reload_changes: 2,
        provenance: 3,
        extension_option_specs: 1,
        describe_extension_option: 3,
        extension_provenance: 4
      ]
    ],
    Minga.Config.Hooks => [
      named: [start_link: 1],
      optional_first: [register: 3, run: 3, reset: 1]
    ],
    Minga.Config.Advice => [
      named: [start_link: 1],
      optional_first: [
        register: 4,
        wrap: 3,
        wrap_at_completion: 4,
        invoke: 4,
        has_advice?: 3,
        advised?: 2,
        reset: 1
      ],
      first: [disabled?: 4, wrap_sidebar: 4]
    ],
    Minga.Config.ThemeRegistry => [
      shared: [
        start_link: 0,
        start_link: 1,
        available: 0,
        register_themes: 2,
        unregister_source: 1,
        stored_themes: 0,
        stored_sources: 0,
        get_theme: 1
      ]
    ],
    Minga.Config.ModelineSegments => [
      named: [start_link: 1],
      shared: [register: 3, register: 4, register!: 3],
      optional_first: [
        unregister: 2,
        unregister_source: 2,
        reset: 1,
        reset_warnings: 1,
        lookup: 2,
        names_for_side: 2,
        list: 1
      ],
      first: [register: 5, warn_once: 3]
    ],
    Minga.Command.Registry => [
      named: [start_link: 1],
      optional_first: [unregister_source: 2, reset: 1],
      first: [
        register: 4,
        register: 5,
        register_command: 2,
        register_command: 3,
        register_command: 4,
        register_provider: 3,
        register_commands: 3,
        unregister: 2,
        lookup: 2,
        lookup_registered: 2,
        lookup_owned: 2,
        current_registration?: 3,
        all: 1,
        detail: 3,
        details: 2,
        visible_registrations: 3,
        available?: 1
      ]
    ],
    Minga.Extension.Registry => [
      named: [start_link: 1],
      optional_first: [
        register: 4,
        register_module: 4,
        register_git: 4,
        register_hex: 4,
        unregister: 2,
        all: 1,
        in_config_order: 1,
        get: 2,
        update: 3,
        update_entry: 3,
        reset: 1
      ],
      first: [restore_entries: 2]
    ],
    Minga.Keymap.Active => [
      named: [start_link: 1],
      optional_first: [
        leader_trie: 1,
        normal_overrides: 1,
        normal_bindings: 1,
        mode_trie: 2,
        filetype_trie: 2,
        filetype_mode_trie: 3,
        resolve_mode_binding: 4,
        scope_overrides: 1,
        scope_trie: 3,
        unregister_source: 2,
        reset: 1
      ],
      first: [
        leader_command_at: 2,
        leader_keys_for: 2,
        routing_revision: 1,
        scope_declarations: 1,
        bind: 6,
        unbind: 4
      ],
      shared: [bind: 4, unbind: 2],
      keymap_bind_with_opts: [bind: 5],
      keymap_unbind_with_opts: [unbind: 3],
      optional_last: [leader_key: 2]
    ],
    Minga.Popup.Registry => [
      optional_first: [init: 1, clear: 1, list: 1],
      optional_last: [register: 2, unregister: 2, match: 2]
    ]
  }

  @config_owner_calls (for {module, groups} <- @config_owners,
                           {kind, functions} <- groups,
                           {function, arity} <- functions,
                           {call_arity, owner} <-
                             (case kind do
                                :optional_first -> [{arity - 1, :shared}, {arity, 0}]
                                :optional_last -> [{arity - 1, :shared}, {arity, arity - 1}]
                                :first -> [{arity, 0}]
                                :named -> [{arity - 1, :shared}, {arity, :named}]
                                kind -> [{arity, kind}]
                              end),
                           into: %{} do
                         {{inspect(module), function, call_arity}, owner}
                       end)

  @default_owner_getters %{
    "Minga.Config.Options" => "Minga.Config.Options",
    "Minga.Keymap" => "Minga.Keymap.Active"
  }

  @impl Credo.Check
  def run(%SourceFile{} = source_file, params) do
    if test_file?(source_file) do
      issue_meta = IssueMeta.for(source_file, params)
      legacy = Map.get(Params.get(params, :legacy, __MODULE__), source_file.filename, %{})

      {issues, unused} =
        source_file
        |> Credo.Code.prewalk(&find_global_state_calls/2)
        |> Enum.sort_by(fn {_trigger, line} -> line end)
        |> Enum.reduce({[], legacy}, fn {trigger, line}, {issues, unused} ->
          case unused do
            %{^trigger => 1} ->
              {issues, Map.delete(unused, trigger)}

            %{^trigger => count} when count > 1 ->
              {issues, %{unused | trigger => count - 1}}

            %{} ->
              {[make_issue(issue_meta, trigger, line) | issues], unused}
          end
        end)

      issues =
        if Params.get(params, :config_owners, __MODULE__) do
          source_file
          |> SourceFile.ast()
          |> find_config_owner_calls(%{}, issues, issue_meta)
        else
          issues
        end

      Enum.reduce(unused, issues, fn {trigger, count}, acc ->
        issue =
          format_issue(issue_meta,
            message:
              "Remove #{count} stale baseline count(s) for #{trigger} from credo/checks/no_global_state_in_test_baseline.tsv.",
            trigger: Issue.no_trigger()
          )

        [issue | acc]
      end)
    else
      []
    end
  end

  # ETS mutations on a named table (literal atom): :ets.insert(:my_table, ...)
  # Flagged because named tables are global singletons.
  defp find_global_state_calls(
         {{:., _, [:ets, func]}, meta, [first_arg | _rest]} = ast,
         findings
       )
       when func in @ets_mutation_funcs and is_atom(first_arg) do
    {ast, [{":ets.#{func}", meta[:line]} | findings]}
  end

  # ETS mutations on a variable reference: :ets.insert(table, ...)
  # Allowed because the table is assumed test-local (created per-test).
  defp find_global_state_calls(
         {{:., _, [:ets, func]}, _meta, _args} = ast,
         findings
       )
       when func in @ets_mutation_funcs do
    {ast, findings}
  end

  # Erlang module calls: :persistent_term.put(...)
  defp find_global_state_calls(
         {{:., _, [mod_atom, func]}, meta, _args} = ast,
         findings
       )
       when is_atom(mod_atom) and is_atom(func) do
    case find_match([mod_atom], func) do
      nil -> {ast, findings}
      trigger -> {ast, [{trigger, meta[:line]} | findings]}
    end
  end

  # Elixir module calls: Application.put_env(...), EventBus.broadcast(...)
  defp find_global_state_calls(
         {{:., _, [{:__aliases__, _, mod_parts}, func]}, meta, _args} = ast,
         findings
       )
       when is_atom(func) do
    case find_match(mod_parts, func) do
      nil -> {ast, findings}
      trigger -> {ast, [{trigger, meta[:line]} | findings]}
    end
  end

  defp find_global_state_calls(ast, findings), do: {ast, findings}

  defp find_match(mod_parts, func) do
    Enum.find_value(@global_state_calls, fn {expected_parts, expected_func, trigger} ->
      if mod_parts == expected_parts and func == expected_func, do: trigger
    end)
  end

  # Only sibling forms in a block see aliases declared earlier in that block.
  # A nested module, function, or branch inherits but doesn't change that scope.
  defp find_config_owner_calls({:__block__, _, forms}, aliases, issues, issue_meta) do
    find_config_owner_calls_in_block(forms, aliases, issues, issue_meta)
  end

  defp find_config_owner_calls({:quote, _, _args}, _aliases, issues, _issue_meta), do: issues

  defp find_config_owner_calls(
         {:&, _, [{:/, _, [{{:., _, [_module, _fun]}, _, []}, arity]}]},
         _aliases,
         issues,
         _issue_meta
       )
       when is_integer(arity),
       do: issues

  defp find_config_owner_calls(
         {:|>, _, [left, {{:., _, [_module, function]} = dot, meta, args}]},
         aliases,
         issues,
         issue_meta
       )
       when is_atom(function) and is_list(args) do
    find_config_owner_calls({dot, meta, [left | args]}, aliases, issues, issue_meta)
  end

  defp find_config_owner_calls(
         {{:., _, [module, function]}, meta, args},
         aliases,
         issues,
         issue_meta
       )
       when is_atom(function) and is_list(args) do
    name = resolve_module(module, aliases)
    arity = length(args)

    issues =
      add_config_owner_issue(
        {name, function, arity},
        args,
        aliases,
        meta[:line],
        issues,
        issue_meta
      )

    issues = find_config_owner_calls(module, aliases, issues, issue_meta)
    find_config_owner_calls(args, aliases, issues, issue_meta)
  end

  defp find_config_owner_calls({form, _, args}, aliases, issues, issue_meta) when is_list(args) do
    issues = find_config_owner_calls(form, aliases, issues, issue_meta)
    find_config_owner_calls(args, aliases, issues, issue_meta)
  end

  defp find_config_owner_calls({left, right}, aliases, issues, issue_meta) do
    issues = find_config_owner_calls(left, aliases, issues, issue_meta)
    find_config_owner_calls(right, aliases, issues, issue_meta)
  end

  defp find_config_owner_calls(forms, aliases, issues, issue_meta) when is_list(forms) do
    Enum.reduce(forms, issues, &find_config_owner_calls(&1, aliases, &2, issue_meta))
  end

  defp find_config_owner_calls(_ast, _aliases, issues, _issue_meta), do: issues

  defp find_config_owner_calls_in_block(
         [{declaration, _, [target | options]} | rest],
         aliases,
         issues,
         issue_meta
       )
       when declaration in [:alias, :require] do
    aliases = record_alias(declaration, target, options, aliases)
    find_config_owner_calls_in_block(rest, aliases, issues, issue_meta)
  end

  defp find_config_owner_calls_in_block([form | rest], aliases, issues, issue_meta) do
    issues = find_config_owner_calls(form, aliases, issues, issue_meta)
    find_config_owner_calls_in_block(rest, aliases, issues, issue_meta)
  end

  defp find_config_owner_calls_in_block([], _aliases, issues, _issue_meta), do: issues

  defp record_alias(:alias, target, options, aliases), do: put_aliases(target, options, aliases)

  defp record_alias(:require, target, [options], aliases) when is_list(options) do
    case Keyword.get(options, :as) do
      {:__aliases__, _, [short]} -> Map.put(aliases, short, resolve_module(target, aliases))
      _alias -> aliases
    end
  end

  defp record_alias(:require, _target, _options, aliases), do: aliases

  defp put_aliases({{:., _, [base, :{}]}, _, children}, _options, aliases) do
    prefix = resolve_module(base, aliases)

    Enum.reduce(children, aliases, fn
      {:__aliases__, _, parts}, acc ->
        name = if prefix, do: join_module_parts([prefix | parts])
        Map.put(acc, List.last(parts), name)

      _child, acc ->
        acc
    end)
  end

  defp put_aliases(target, options, aliases) do
    case alias_name(target, options) do
      nil -> aliases
      short -> Map.put(aliases, short, resolve_module(target, aliases))
    end
  end

  defp alias_name(target, [opts]) when is_list(opts) do
    case Keyword.get(opts, :as) do
      {:__aliases__, _, [short]} -> short
      false -> nil
      _ -> alias_name(target, [])
    end
  end

  defp alias_name({:__aliases__, _, parts}, _options), do: List.last(parts)
  defp alias_name(_target, _options), do: nil

  defp resolve_module({:__aliases__, _, [:"Elixir" | parts]}, _aliases),
    do: join_module_parts(parts)

  defp resolve_module({:__aliases__, _, [first | rest]}, aliases) when is_atom(first) do
    case Map.fetch(aliases, first) do
      {:ok, nil} -> nil
      {:ok, prefix} -> join_module_parts([prefix | rest])
      :error -> join_module_parts([first | rest])
    end
  end

  defp resolve_module(atom, _aliases) when is_atom(atom), do: inspect(atom)
  defp resolve_module(_ast, _aliases), do: nil

  defp join_module_parts([name]) when is_binary(name), do: name

  defp join_module_parts(parts) do
    if Enum.all?(parts, &(is_atom(&1) or is_binary(&1))) do
      Enum.map_join(parts, ".", &to_string/1)
    end
  end

  defp add_config_owner_issue(
         {module, function, arity} = call,
         args,
         aliases,
         line,
         issues,
         issue_meta
       ) do
    with {:ok, owner} <- Map.fetch(@config_owner_calls, call),
         :shared <- config_owner(owner, args, module, aliases) do
      trigger = "#{module}.#{function}/#{arity}"

      [
        format_issue(issue_meta,
          message:
            "#{trigger} accesses shared config state in a test. Use a private owner instead.",
          trigger: trigger,
          line_no: line
        )
        | issues
      ]
    else
      _not_shared -> issues
    end
  end

  defp config_owner(:shared, _args, _module, _aliases), do: :shared

  defp config_owner(:named, [opts], module, aliases) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.fetch(opts, :name) do
        :error -> :shared
        {:ok, name} -> config_owner(name, module, aliases)
      end
    end
  end

  defp config_owner(:named, _args, _module, _aliases), do: nil

  # The explicit-server bind/5 clause requires a mode, string key, atom command and string description.
  defp config_owner(
         :keymap_bind_with_opts,
         [first, second, third, fourth, fifth],
         module,
         aliases
       ) do
    if is_binary(second) or is_atom(third) or is_binary(fourth) or is_list(fifth),
      do: :shared,
      else: config_owner(first, module, aliases)
  end

  # The explicit-server unbind/3 clause requires a mode and string key.
  defp config_owner(:keymap_unbind_with_opts, [first, second, third], module, aliases) do
    if is_binary(second) or is_list(third),
      do: :shared,
      else: config_owner(first, module, aliases)
  end

  defp config_owner(index, args, module, aliases) do
    config_owner(Enum.at(args, index), module, aliases)
  end

  defp config_owner(owner, module, aliases) do
    if owner_name(owner, aliases) == module, do: :shared
  end

  defp owner_name({{:., _, [module, :default_server]}, _, []}, aliases) do
    Map.get(@default_owner_getters, resolve_module(module, aliases))
  end

  defp owner_name(ast, aliases), do: resolve_module(ast, aliases)

  defp make_issue(issue_meta, trigger, line_no) do
    format_issue(issue_meta,
      message: "#{trigger} mutates global state in a test. Isolate the state source instead.",
      trigger: trigger,
      line_no: line_no
    )
  end

  defp test_file?(%SourceFile{} = source_file) do
    filename = Path.expand(source_file.filename)
    String.contains?(filename, "/test/") and not String.ends_with?(filename, "/test_helper.exs")
  end
end
