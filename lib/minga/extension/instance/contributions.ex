defmodule Minga.Extension.Instance.Contributions do
  @moduledoc "Registration, callback admission, finalization, and cleanup for one Instance."

  alias Minga.Command
  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.CallbackInvoker
  alias Minga.Extension.CallbackRegistry
  alias Minga.Extension.CodeLease
  alias Minga.Extension.ContributionCleanup
  alias Minga.Extension.Instance.Artifact
  alias Minga.Extension.InvocationContext
  alias Minga.Extension.Publication
  alias Minga.Log

  @type result :: :ok | {:error, term()}
  @type setup_sidebars ::
          {CodeLease.activation() | nil, InvocationContext.publication_context(), map()}

  @doc "Runs setup callbacks which must complete before a runtime child starts."
  @spec prepare_runtime(atom(), Artifact.t(), keyword(), keyword()) ::
          {:ok, setup_sidebars()} | {:error, term()}
  def prepare_runtime(name, artifact, config, opts) do
    with :ok <- register_options(name, artifact.module, config),
         {:ok, {activation, publication}} <- prepare_setup_publication(artifact, opts),
         {:ok, sidebars} <- call_init(artifact, config, publication),
         :ok <- register_modeline_segments(artifact.module, name, opts) do
      {:ok, {activation, publication, sidebars}}
    end
  end

  @doc "Finishes accepted setup and claims the result before the Instance replies to callers."
  @spec finish_setup(setup_sidebars(), CodeLease.startup() | nil, (-> result())) :: result()
  def finish_setup({_activation, %{host: _} = publication, sidebars}, startup, project) do
    case Publication.publish_sidebar_setup(publication, sidebars, startup, project) do
      :ok ->
        CodeLease.claim_startup(startup, :publication)

      {:error, {:sidebar_setup, reason}} ->
        {:error, "could not publish setup sidebars: #{inspect(reason)}"}

      {:error, _reason} = error ->
        error
    end
  end

  def finish_setup({_activation, _editorless, sidebars}, startup, project)
      when map_size(sidebars) == 0 do
    with :ok <- project.(),
         :ok <- CodeLease.open_startup(startup) do
      CodeLease.claim_startup(startup, :local)
    end
  end

  @doc "Registers all runtime contributions after the child is alive."
  @spec register_runtime(atom(), Artifact.t(), keyword()) :: result()
  def register_runtime(name, artifact, opts) do
    command_registry = Keyword.get(opts, :command_registry, Minga.Command.Registry)
    keymap = Keyword.get(opts, :keymap, Minga.Keymap.Active)

    with :ok <- register_commands(artifact, name, command_registry, opts),
         :ok <- register_keybinds(artifact, keymap),
         :ok <- register_event_handlers(artifact.module, name, opts) do
      refresh_panel_commands(artifact, opts)
    end
  end

  @doc "Reserves startup readiness before the Registry or sidebar is exposed."
  @spec arm_runtime(Artifact.t(), setup_sidebars(), pid(), keyword()) ::
          {:ok, CodeLease.startup()} | {:error, term()}
  def arm_runtime(artifact, {activation, publication, _sidebars}, runtime, opts) do
    finalizer =
      case publication do
        %{host: %{owner: owner}} -> owner
        _editorless -> self()
      end

    CodeLease.arm_startup(artifact.source, activation, runtime,
      server: code_lease(opts),
      finalizer: finalizer
    )
  end

  @doc """
  Registers a running extension's options, commands and keybindings again.

  A config reload resets the option, command and keymap registries while an extension it could not stop keeps running. Every other runtime contribution lives in a registry the reload does not reset, and its code-lease source stays active.
  """
  @spec restore_after_config_reset(atom(), Artifact.t(), keyword(), keyword()) :: result()
  def restore_after_config_reset(name, artifact, config, opts) do
    command_registry = Keyword.get(opts, :command_registry, Minga.Command.Registry)
    keymap = Keyword.get(opts, :keymap, Minga.Keymap.Active)

    with :ok <- register_options(name, artifact.module, config),
         :ok <- register_commands(artifact, name, command_registry, opts),
         :ok <- register_keybinds(artifact, keymap) do
      refresh_panel_commands(artifact, opts)
    end
  end

  @spec refresh_panel_commands(Artifact.t(), keyword()) :: result()
  defp refresh_panel_commands(%Artifact{manifest: %{commands: []}}, _opts), do: :ok

  defp refresh_panel_commands(artifact, opts) do
    case CodeLease.publication_origin(artifact.source, :bound, server: code_lease(opts)) do
      {:ok, origin} ->
        commands = MapSet.new(artifact.manifest.commands, &elem(&1, 0))
        Publication.refresh_commands(origin, commands)

      {:error, :publication_context_unavailable} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  @doc "Registers lazy command/key stubs which activate through the captured Instance."
  @spec register_stub(
          GenServer.server(),
          atom(),
          Minga.Extension.Entry.t(),
          Artifact.t(),
          keyword(),
          keyword()
        ) :: result()
  def register_stub(instance, name, declaration, artifact, config, opts) do
    command_registry = Keyword.get(opts, :command_registry, Command.Registry)
    keymap = Keyword.get(opts, :keymap, Minga.Keymap.Active)

    with :ok <- register_options(name, artifact.module, config),
         :ok <-
           register_stub_commands(instance, name, declaration, artifact, command_registry) do
      register_keybinds(artifact, keymap)
    end
  end

  @doc "Runs one source finalizer inside an Instance-owned bounded worker."
  @spec finalize(atom(), atom(), map(), keyword()) :: :ok | {:error, term()}
  def finalize(name, family, context, opts) do
    source = {:extension, name}
    cleanup_opts = opts |> Keyword.take([:callbacks]) |> Keyword.put(:context, context)

    lifecycle_span(name, :quiesce, fn ->
      ContributionCleanup.finalize_source(source, family, cleanup_opts)
    end)
  end

  @doc "Removes all source-owned contributions exactly once per cleanup attempt."
  @spec cleanup(atom(), keyword()) :: :ok | {:error, [map()]}
  def cleanup(name, opts) do
    source = {:extension, name}

    callback_registry =
      Keyword.get(opts, :callback_registry, Minga.Extension.CallbackRegistry.default_table())

    callbacks =
      opts
      |> Keyword.get(:callbacks, %{})
      |> Map.put_new(:callback_registry, fn cleanup_source ->
        Minga.Extension.CallbackRegistry.unregister_source(cleanup_source, callback_registry)
      end)
      |> ContributionCleanup.merge_callbacks()

    cleanup_opts = [
      command_registry: Keyword.get(opts, :command_registry, Minga.Command.Registry),
      keymap: Keyword.get(opts, :keymap, Minga.Keymap.Active),
      callbacks: callbacks
    ]

    lifecycle_span(name, :cleanup, fn ->
      ordinary = ContributionCleanup.unregister_source(source, cleanup_opts)

      publication =
        case Keyword.get(opts, :retired_publication) do
          nil ->
            :ok

          origin ->
            ContributionCleanup.finalize_source(
              source,
              :panel_publication,
              Keyword.put(cleanup_opts, :context, origin)
            )
        end

      combine_cleanup(ordinary, publication)
    end)
  end

  @spec combine_cleanup(:ok | {:error, [map()]}, :ok | {:error, map()}) :: :ok | {:error, [map()]}
  defp combine_cleanup(result, :ok), do: result
  defp combine_cleanup(:ok, {:error, failure}), do: {:error, [failure]}
  defp combine_cleanup({:error, failures}, {:error, failure}), do: {:error, [failure | failures]}

  @spec lifecycle_span(atom(), atom(), (-> result)) :: result when result: var
  defp lifecycle_span(name, phase, fun) do
    Minga.Telemetry.span_with_stop_metadata(
      [:minga, :extension, :lifecycle],
      %{extension: name, phase: phase},
      fn ->
        result = fun.()
        metadata = if match?({:error, _}, result), do: %{outcome: :error}, else: %{outcome: :ok}
        {result, metadata}
      end
    )
  end

  @doc "Runs extension option validation."
  @spec register_options(atom(), module(), keyword()) :: result()
  def register_options(name, module, config) do
    if function_exported?(module, :__option_schema__, 0) do
      Minga.Config.register_extension_schema(name, module.__option_schema__(), config)
    else
      :ok
    end
  rescue
    error -> {:error, "__option_schema__/0 crashed: #{Exception.message(error)}"}
  end

  @spec prepare_setup_publication(Artifact.t(), keyword()) ::
          {:ok, {CodeLease.activation(), InvocationContext.publication_context()}}
          | {:error, term()}
  defp prepare_setup_publication(artifact, opts) do
    case Keyword.fetch(opts, :publication_owner) do
      {:ok, :editorless} ->
        with {:ok, {activation, nil}} <- prepare_publication(artifact, nil, opts) do
          {:ok, {activation, {:editorless_setup, artifact.source, artifact.owned_modules}}}
        end

      owner ->
        with {:ok, host} <- setup_publication_host(owner) do
          prepare_publication(artifact, host, opts)
        end
    end
  end

  @spec prepare_publication(Artifact.t(), Publication.t() | nil, keyword()) ::
          {:ok, {CodeLease.activation(), Publication.origin() | nil}} | {:error, term()}
  defp prepare_publication(artifact, host, opts) do
    CodeLease.prepare_activation(artifact.source, artifact.owned_modules, host,
      server: code_lease(opts),
      sidebar_policy: artifact.sidebar_policy
    )
  end

  @spec setup_publication_host({:ok, term()} | :error) ::
          {:ok, Publication.t() | nil} | {:error, term()}
  defp setup_publication_host({:ok, configured}), do: Publication.host(configured)

  defp setup_publication_host(:error) do
    case Publication.host() do
      {:ok, host} -> {:ok, host}
      {:error, :publication_host_unavailable} -> {:ok, nil}
    end
  end

  # init/1 runs with the extension as invocation source, so registration APIs attribute to it.
  @spec call_init(Artifact.t(), keyword(), InvocationContext.publication_context()) ::
          {:ok, map()} | {:error, term()}
  defp call_init(
         %Artifact{source: source, module: module, manifest: manifest} = artifact,
         config,
         publication
       ) do
    case run_init(source, publication, manifest.version, artifact.sidebar_policy, fn ->
           module.init(config)
         end) do
      {:sidebar_setup, {:ok, _state}, sidebars} ->
        {:ok, sidebars}

      {:sidebar_setup_failed, reason} ->
        {:error, "init failed: #{reason}"}

      {:sidebar_setup, {:error, reason}, _} ->
        {:error, "init failed: #{inspect(reason)}"}

      {:sidebar_setup, other, _} ->
        {:error, "init returned unexpected value: #{inspect(other)}"}
    end
  rescue
    error -> {:error, "init crashed: #{Exception.message(error)}"}
  end

  @spec run_init(
          {:extension, atom()},
          InvocationContext.publication_context(),
          String.t(),
          InvocationContext.sidebar_policy(),
          (-> term())
        ) :: term()
  defp run_init(source, publication, version, sidebar_policy, init) do
    InvocationContext.with_publication(source, publication, fn ->
      InvocationContext.with_extension_version(version, fn ->
        InvocationContext.with_sidebar_setup(source, sidebar_policy, init)
      end)
    end)
  end

  @spec register_commands(Artifact.t(), atom(), GenServer.server(), keyword()) :: result()
  defp register_commands(artifact, name, registry, opts) do
    Enum.reduce_while(schema(artifact.module, :__command_schema__), :ok, fn spec, :ok ->
      command = command_from_spec(spec, name, opts)

      case Command.Registry.register_command(
             registry,
             artifact.source,
             command,
             artifact.command_visibility
           ) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  rescue
    error -> {:error, {:command_registration_failed, Exception.message(error)}}
  end

  @spec command_from_spec(Minga.Extension.command_spec(), atom(), keyword()) :: Command.t()
  defp command_from_spec({name, description, command_opts}, extension, opts) do
    {module, function} = Keyword.fetch!(command_opts, :execute)
    admission = code_lease(opts)
    input_schema = Keyword.get(command_opts, :input_schema)

    execute =
      if is_map(input_schema) do
        fn state, args ->
          source = {:extension, extension}
          result = invoke_command(source, module, function, [state, args], admission)
          {:extension_callback, source, module, function, result}
        end
      else
        fn state ->
          source = {:extension, extension}
          result = invoke_command(source, module, function, [state], admission)
          {:extension_callback, source, module, function, result}
        end
      end

    %Command{
      name: name,
      description: description,
      scope: Keyword.get(command_opts, :scope),
      input_schema: input_schema,
      requires_buffer: Keyword.get(command_opts, :requires_buffer, false),
      agent_help: Keyword.get(command_opts, :agent_help, false),
      execute: execute
    }
  end

  @spec invoke_command(CallbackInvoker.source(), module(), atom(), [term()], GenServer.server()) ::
          CallbackInvoker.result(term())
  defp invoke_command(source, module, function, args, admission) do
    case InvocationContext.current_panel() do
      nil ->
        CallbackInvoker.invoke(source, module, function, args, :command, admission)

      {_, {%{source: ^source, host: host, activation: activation} = origin, _binding}} ->
        case CodeLease.publication_origin(source, host, server: admission) do
          {:ok, ^origin} ->
            CallbackInvoker.invoke_in_activation(
              source,
              activation,
              module,
              function,
              args,
              :command,
              origin.admission
            )

          _ ->
            {:error, {:source_unavailable, source, module, function, :stale_activation}}
        end

      _ ->
        {:error, {:source_unavailable, source, module, function, :stale_activation}}
    end
  end

  @spec register_modeline_segments(module(), atom(), keyword()) :: result()
  defp register_modeline_segments(module, extension, opts) do
    Enum.reduce_while(schema(module, :__modeline_segment_schema__), :ok, fn
      {name, segment_opts, {callback_module, callback_function}}, :ok ->
        callback =
          modeline_callback(extension, callback_module, callback_function, code_lease(opts))

        case Minga.Config.ModelineSegments.register(
               name,
               segment_opts,
               callback,
               {:extension, extension}
             ) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, {:modeline_segment_rejected, name, reason}}}
        end
    end)
  rescue
    error -> {:error, {:modeline_segment_registration_failed, Exception.message(error)}}
  end

  @spec modeline_callback(atom(), module(), atom(), GenServer.server()) :: (map() -> term())
  defp modeline_callback(extension, module, function, admission) do
    fn context ->
      source = {:extension, extension}

      result =
        CallbackInvoker.invoke(source, module, function, [context], :modeline_segment, admission)

      {:extension_callback, source, module, function, result}
    end
  end

  @spec register_keybinds(Artifact.t(), GenServer.server()) :: result()
  defp register_keybinds(%Artifact{source: source, keybindings: {regular, focused}}, keymap),
    do: Minga.Keymap.Active.register_extension_bindings(keymap, source, regular, focused)

  @spec register_event_handlers(module(), atom(), keyword()) :: result()
  defp register_event_handlers(module, name, opts) do
    CallbackRegistry.register_extension(name, schema(module, :__editor_event_handler_schema__),
      registry: Keyword.get(opts, :callback_registry, CallbackRegistry.default_table()),
      artifact_admission: Keyword.get(opts, :artifact_admission, ArtifactAdmission)
    )
  end

  @spec register_stub_commands(
          GenServer.server(),
          atom(),
          Minga.Extension.Entry.t(),
          Artifact.t(),
          GenServer.server()
        ) :: result()
  defp register_stub_commands(instance, extension, declaration, artifact, registry) do
    Enum.reduce_while(schema(artifact.module, :__command_schema__), :ok, fn
      {name, description, command_opts}, :ok ->
        requires_buffer = Keyword.get(command_opts, :requires_buffer, false)
        input_schema = Keyword.get(command_opts, :input_schema)
        stub_ctx = {instance, extension, declaration, artifact, registry, name}
        execute = stub_execute_fun(input_schema, stub_ctx)

        command = %Command{
          name: name,
          description: description,
          scope: Keyword.get(command_opts, :scope),
          input_schema: input_schema,
          requires_buffer: requires_buffer,
          agent_help: Keyword.get(command_opts, :agent_help, false),
          execute: execute
        }

        case Command.Registry.register_command(
               registry,
               artifact.source,
               command,
               artifact.command_visibility
             ) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, {:stub_command_rejected, name, reason}}}
        end
    end)
  end

  @spec stub_execute_fun(
          Command.input_schema(),
          {GenServer.server(), atom(), Minga.Extension.Entry.t(), Artifact.t(),
           GenServer.server(), atom()}
        ) :: (term() -> term()) | (term(), map() -> term())
  defp stub_execute_fun(input_schema, stub_ctx) when is_map(input_schema) do
    fn state, args -> run_stub_command(stub_ctx, state, args) end
  end

  defp stub_execute_fun(_input_schema, stub_ctx) do
    fn state -> run_stub_command(stub_ctx, state, nil) end
  end

  @spec run_stub_command(
          {GenServer.server(), atom(), Minga.Extension.Entry.t(), Artifact.t(),
           GenServer.server(), atom()},
          term(),
          map() | nil
        ) :: term()
  defp run_stub_command({instance, extension, declaration, artifact, registry, name}, state, args) do
    case safe_lazy_start(instance, declaration, extension) do
      {:ok, _pid} ->
        execute_autoloaded(registry, artifact, extension, name, state, args)

      {:error, reason} ->
        {:extension_callback, artifact.source, artifact.module, name,
         {:error, {:lazy_activation_failed, extension, reason}}}
    end
  end

  @spec safe_lazy_start(GenServer.server(), Minga.Extension.Entry.t(), atom()) ::
          {:ok, pid()} | {:error, term()}
  defp safe_lazy_start(instance, declaration, extension) do
    case Minga.Extension.Instance.start_deferred(instance, declaration) do
      {:ok, _pid} = started ->
        started

      {:error, reason} = error ->
        Log.warning(:config, "Extension #{extension} lazy activation failed: #{inspect(reason)}")
        error
    end
  catch
    :exit, reason ->
      failure = {:authority_call_exit, extension, reason}
      Log.warning(:config, "Extension #{extension} lazy activation failed: #{inspect(failure)}")
      {:error, failure}
  end

  @spec execute_autoloaded(
          GenServer.server(),
          Artifact.t(),
          atom(),
          atom(),
          term(),
          map() | nil
        ) :: term()
  defp execute_autoloaded(registry, artifact, extension, name, state, args) do
    case Command.Registry.lookup(registry, name) do
      {:ok, %Command{execute: fun}} when is_function(fun, 2) ->
        fun.(state, args || %{})

      {:ok, %Command{execute: fun}} ->
        fun.(state)

      :error ->
        Log.warning(
          :config,
          "Extension #{extension} lazy activation missing command #{name} after start"
        )

        {:extension_callback, artifact.source, artifact.module, name,
         {:error, {:missing_autoloaded_command, extension, name}}}
    end
  rescue
    error ->
      reason = {:command_activation_exception, Exception.message(error)}
      log_lazy_command_failure(extension, name, reason)
      {:extension_callback, artifact.source, artifact.module, name, {:error, reason}}
  catch
    :exit, reason ->
      failure = {:command_activation_exit, reason}
      log_lazy_command_failure(extension, name, failure)
      {:extension_callback, artifact.source, artifact.module, name, {:error, failure}}

    kind, reason ->
      failure = {kind, reason}
      log_lazy_command_failure(extension, name, failure)
      {:extension_callback, artifact.source, artifact.module, name, {:error, failure}}
  end

  @spec log_lazy_command_failure(atom(), atom(), term()) :: :ok
  defp log_lazy_command_failure(extension, name, reason) do
    Log.warning(
      :config,
      "Extension #{extension} lazy command #{name} failed: #{inspect(reason)}"
    )
  end

  @spec schema(module(), atom()) :: [term()]
  defp schema(module, function) do
    if function_exported?(module, function, 0), do: apply(module, function, []), else: []
  end

  @spec code_lease(keyword()) :: GenServer.server()
  defp code_lease(opts), do: Keyword.get(opts, :code_lease, CodeLease)
end
