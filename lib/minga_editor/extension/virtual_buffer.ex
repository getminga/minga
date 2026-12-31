defmodule MingaEditor.Extension.VirtualBuffer do
  @moduledoc """
  Creates, updates, queries, and closes source-owned read-only virtual buffers for extensions.

  Each virtual buffer is owned by the calling extension source (`{:extension, name}`). Extensions can reuse a buffer by `key`, apply theme-aware semantic decorations without depending on internal decoration structs, update content in place without stealing focus, and rely on automatic teardown during source unload.

  See the [virtual buffers guide](https://github.com/getminga/minga/blob/main/docs/EXTENSION_API.md#virtual-buffers) for opening a buffer and controlling its placement.
  """

  alias Minga.Buffer
  alias Minga.Core.Decorations
  alias Minga.Extension.ContributionCleanup
  alias Minga.Extension.InvocationContext
  alias Minga.Language
  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.VirtualBuffer.DecorationCompiler
  alias MingaEditor.Extension.VirtualBuffer.Spec
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.VirtualBuffers
  alias MingaEditor.State.Windows

  @type state :: EditorAPI.state()
  @type source :: ContributionCleanup.contribution_source()
  @type open_result :: {:ok, state(), pid()} | {:error, term()}
  @type close_result :: {:ok, state()} | {:error, term()}

  @doc "Opens a source-owned virtual buffer, reusing a live buffer with the same `{source, key}`."
  @spec open(state(), Spec.t()) :: open_result()
  def open(%EditorState{} = state, %Spec{} = spec) do
    with {:ok, source} <- current_extension_source() do
      open_for_source(state, source, spec)
    end
  end

  @doc """
  Updates a source-owned virtual buffer identified by pid or key without stealing focus.

  When passed a keyword list or map that omits `:decorations`, existing decorations are preserved. Passing `decorations: [...]` or a `%Spec{}` replaces them.
  """
  @spec update(state(), pid() | term(), Spec.t() | keyword() | map()) :: open_result()
  def update(%EditorState{} = state, pid_or_key, spec_or_opts) do
    with {:ok, source} <- current_extension_source(),
         {:ok, pid, entry} <- resolve_owned(state, source, pid_or_key),
         {:ok, attrs} <- build_update_attrs(pid, entry, spec_or_opts) do
      if attrs.title == entry.title do
        replace_in_place(state, pid, entry, attrs)
      else
        swap_buffer(state, source, pid, entry, attrs)
      end
    end
  end

  @doc "Closes and retires a source-owned virtual buffer identified by pid or key."
  @spec close(state(), pid() | term()) :: close_result()
  def close(%EditorState{} = state, pid_or_key) do
    with {:ok, source} <- current_extension_source(),
         {:ok, pid, _entry} <- resolve_owned(state, source, pid_or_key) do
      stop_buffer(pid)
      {:ok, BufferRegistry.retire_dead_buffer(state, pid)}
    end
  end

  @doc "Finds a live virtual buffer owned by the calling extension source by key, or returns `nil`."
  @spec find(state(), term()) :: pid() | nil
  def find(%EditorState{} = state, key) do
    with {:ok, source} <- current_extension_source(),
         pid when is_pid(pid) <-
           BufferLifecycle.find_virtual_buffer(state.buffer_lifecycle, source, key) do
      if Process.alive?(pid), do: pid
    else
      _missing -> nil
    end
  end

  @doc "Returns the metadata attached to a virtual buffer when owned by the calling extension source."
  @spec get_meta(state(), pid()) :: {:ok, term()} | :error
  def get_meta(%EditorState{} = state, pid) when is_pid(pid) do
    with {:ok, source} <- current_extension_source(),
         {:ok, entry} <-
           BufferLifecycle.get_owned_virtual_buffer(state.buffer_lifecycle, source, pid) do
      {:ok, entry.meta}
    else
      _other -> :error
    end
  end

  @doc "Lists `{pid, meta}` pairs for all virtual buffers owned by the calling extension source."
  @spec list(state()) :: [{pid(), term()}]
  def list(%EditorState{} = state) do
    case current_extension_source() do
      {:ok, source} ->
        state.buffer_lifecycle
        |> BufferLifecycle.list_virtual_buffers(source)
        |> Enum.map(fn {pid, entry} -> {pid, entry.meta} end)

      {:error, _reason} ->
        []
    end
  end

  @doc "Stops and retires every virtual buffer owned by `source` during unload cleanup."
  @spec remove_source(state(), source()) :: state()
  def remove_source(%EditorState{} = state, source) do
    pids =
      state.buffer_lifecycle
      |> BufferLifecycle.list_virtual_buffers(source)
      |> Enum.map(&elem(&1, 0))

    Enum.reduce(pids, state, fn pid, acc ->
      stop_buffer(pid)
      BufferRegistry.retire_dead_buffer(acc, pid)
    end)
  end

  @spec open_for_source(EditorState.t(), source(), Spec.t()) :: open_result()
  defp open_for_source(state, source, %Spec{} = spec) do
    result =
      case existing_keyed_buffer(state, source, spec.key) do
        {:live, pid, entry} ->
          reuse_or_replace(state, source, pid, entry, spec)

        {:dead, pid} ->
          state = BufferRegistry.retire_dead_buffer(state, pid)
          open_fresh(state, source, spec, spec.activate?)

        :none ->
          open_fresh(state, source, spec, spec.activate?)
      end

    with {:ok, updated, pid} <- result do
      updated = if spec.activate?, do: Sidebar.leave_extension_focus(updated), else: updated
      {:ok, updated, pid}
    end
  end

  @spec existing_keyed_buffer(EditorState.t(), source(), term()) ::
          {:live, pid(), VirtualBuffers.entry()} | {:dead, pid()} | :none
  defp existing_keyed_buffer(_state, _source, nil), do: :none

  defp existing_keyed_buffer(state, source, key) do
    case BufferLifecycle.find_virtual_buffer(state.buffer_lifecycle, source, key) do
      nil -> :none
      pid -> classify_existing_buffer(state, source, pid)
    end
  end

  @spec classify_existing_buffer(EditorState.t(), source(), pid()) ::
          {:live, pid(), VirtualBuffers.entry()} | {:dead, pid()} | :none
  defp classify_existing_buffer(state, source, pid) do
    if Process.alive?(pid) do
      case BufferLifecycle.get_owned_virtual_buffer(state.buffer_lifecycle, source, pid) do
        {:ok, entry} -> {:live, pid, entry}
        :error -> :none
      end
    else
      {:dead, pid}
    end
  end

  @spec reuse_or_replace(EditorState.t(), source(), pid(), VirtualBuffers.entry(), Spec.t()) ::
          open_result()
  defp reuse_or_replace(state, source, pid, entry, %Spec{} = spec) do
    attrs = %{
      title: spec.title,
      content: spec.content,
      decorations: spec.decorations,
      cursor: spec.cursor,
      meta: spec.meta,
      filetype: spec.filetype,
      filename_hint: spec.filename_hint
    }

    with {:ok, _title} <- validate_title(spec.title),
         {:ok, _content} <- validate_content(spec.content) do
      if entry.title == spec.title do
        reuse_in_place(state, pid, entry, attrs, spec.activate?)
      else
        replace_with_new_buffer(state, source, pid, entry.key, attrs, spec.activate?)
      end
    end
  end

  @spec reuse_in_place(EditorState.t(), pid(), VirtualBuffers.entry(), map(), boolean()) ::
          open_result()
  defp reuse_in_place(state, pid, entry, attrs, activate?) do
    with {:ok, updated, ^pid} <- replace_in_place(state, pid, entry, attrs) do
      updated = if activate?, do: activate_buffer(updated, pid), else: updated
      {:ok, updated, pid}
    end
  end

  @spec replace_with_new_buffer(EditorState.t(), source(), pid(), term(), map(), boolean()) ::
          open_result()
  defp replace_with_new_buffer(state, source, pid, key, attrs, activate?) do
    with {:ok, replacement} <- start_virtual_buffer(state, attrs),
         {:ok, installed} <-
           install_virtual_buffer(state, source, key, attrs, replacement, activate?) do
      stop_buffer(pid)
      {:ok, BufferRegistry.retire_dead_buffer(installed, pid), replacement}
    end
  end

  @spec open_fresh(EditorState.t(), source(), Spec.t(), boolean()) :: open_result()
  defp open_fresh(state, source, %Spec{} = spec, activate?) do
    attrs = %{
      title: spec.title,
      content: spec.content,
      decorations: spec.decorations,
      cursor: spec.cursor,
      meta: spec.meta,
      filetype: spec.filetype,
      filename_hint: spec.filename_hint
    }

    with {:ok, pid} <- start_virtual_buffer(state, attrs),
         {:ok, updated} <- install_virtual_buffer(state, source, spec.key, attrs, pid, activate?) do
      {:ok, updated, pid}
    end
  end

  @spec start_virtual_buffer(EditorState.t(), map()) :: {:ok, pid()} | {:error, term()}
  defp start_virtual_buffer(state, attrs) do
    filetype = resolve_filetype(attrs.filetype, attrs.filename_hint)

    with {:ok, title} <- validate_title(attrs.title),
         {:ok, content} <- validate_content(attrs.content),
         {:ok, cursor} <- validate_cursor(attrs.cursor),
         {:ok, compiled} <- prepare_decorations(attrs.decorations, state.appearance.theme),
         {:ok, pid} <-
           Buffer.start_link(
             content: content,
             buffer_type: :nofile,
             read_only: true,
             buffer_name: title,
             filetype: filetype,
             options_server: state.interaction.options_server
           ) do
      :ok = Buffer.batch_decorations(pid, &apply_prepared_decorations(&1, compiled))

      if cursor, do: Buffer.move_to(pid, cursor)
      {:ok, pid}
    end
  end

  @spec install_virtual_buffer(EditorState.t(), source(), term(), map(), pid(), boolean()) ::
          {:ok, EditorState.t()}
  defp install_virtual_buffer(state, source, key, attrs, pid, activate?) do
    lifecycle =
      BufferLifecycle.put_virtual_buffer(
        state.buffer_lifecycle,
        pid,
        source,
        key,
        %{title: attrs.title, meta: attrs.meta}
      )

    state = %{state | buffer_lifecycle: lifecycle}

    updated =
      if activate? do
        BufferRegistry.add_buffer(state, pid)
      else
        BufferRegistry.add_background_buffer(state, pid)
      end

    {:ok, updated}
  end

  @spec replace_in_place(EditorState.t(), pid(), VirtualBuffers.entry(), map()) :: open_result()
  defp replace_in_place(state, pid, _entry, attrs) do
    with {:ok, title} <- validate_title(attrs.title),
         {:ok, content} <- validate_content(attrs.content),
         {:ok, compiled} <- prepare_decorations(attrs.decorations, state.appearance.theme),
         {:ok, cursor} <- resolve_update_cursor(pid, attrs.cursor) do
      :ok =
        Buffer.replace_content_with_decorations(
          pid,
          content,
          fn decs ->
            Decorations.batch(decs, &apply_prepared_decorations(&1, compiled))
          end,
          cursor: cursor
        )

      lifecycle =
        BufferLifecycle.update_virtual_buffer(state.buffer_lifecycle, pid, %{
          title: title,
          meta: attrs.meta
        })

      {:ok, %{state | buffer_lifecycle: lifecycle}, pid}
    end
  catch
    :exit, {:noproc, _call} -> {:error, :closed_buffer}
    :exit, {:normal, _call} -> {:error, :closed_buffer}
    :exit, {:shutdown, _call} -> {:error, :closed_buffer}
  end

  @spec swap_buffer(EditorState.t(), source(), pid(), VirtualBuffers.entry(), map()) ::
          open_result()
  defp swap_buffer(state, source, old_pid, entry, attrs) do
    was_active? = state.workspace.buffers.active == old_pid

    with {:ok, _title} <- validate_title(attrs.title),
         {:ok, _content} <- validate_content(attrs.content),
         {:ok, _compiled} <- prepare_decorations(attrs.decorations, state.appearance.theme),
         {:ok, cursor} <- resolve_update_cursor(old_pid, attrs.cursor),
         {:ok, new_pid} <- start_virtual_buffer(state, %{attrs | cursor: cursor}),
         {:ok, installed} <-
           install_virtual_buffer(state, source, entry.key, attrs, new_pid, was_active?) do
      stop_buffer(old_pid)
      {:ok, BufferRegistry.retire_dead_buffer(installed, old_pid), new_pid}
    end
  end

  @spec prepare_decorations(term(), MingaEditor.UI.Theme.t()) ::
          {:ok, {:compiled, DecorationCompiler.compiled()} | {:preserve, Decorations.t()}}
          | DecorationCompiler.error()
  defp prepare_decorations({:preserve, %Decorations{} = existing}, _theme),
    do: {:ok, {:preserve, existing}}

  defp prepare_decorations(items, theme) do
    case DecorationCompiler.compile(items, theme) do
      {:ok, compiled} -> {:ok, {:compiled, compiled}}
      {:error, _reason} = error -> error
    end
  end

  @spec apply_prepared_decorations(
          Decorations.t(),
          {:compiled, DecorationCompiler.compiled()} | {:preserve, Decorations.t()}
        ) :: Decorations.t()
  defp apply_prepared_decorations(decs, {:compiled, compiled}),
    do: DecorationCompiler.apply_compiled(decs, compiled)

  defp apply_prepared_decorations(_decs, {:preserve, existing}), do: existing

  @spec activate_buffer(EditorState.t(), pid()) :: EditorState.t()
  defp activate_buffer(state, pid) do
    case Windows.find_by_buffer(state.workspace.windows, pid) do
      {window_id, _window} -> MingaEditor.WindowFocus.focus(state, window_id)
      nil -> BufferRegistry.add_buffer(state, pid)
    end
  end

  @spec build_update_attrs(pid(), VirtualBuffers.entry(), Spec.t() | keyword() | map()) ::
          {:ok, map()} | {:error, term()}
  defp build_update_attrs(_pid, entry, %Spec{} = spec) do
    with {:ok, title} <- validate_title(spec.title),
         {:ok, content} <- validate_content(spec.content) do
      {:ok,
       %{
         title: title,
         content: content,
         decorations: spec.decorations,
         cursor: spec.cursor,
         meta: if(is_nil(spec.meta), do: entry.meta, else: spec.meta),
         filetype: spec.filetype,
         filename_hint: spec.filename_hint
       }}
    end
  end

  defp build_update_attrs(pid, entry, opts) when is_list(opts) do
    build_update_attrs(pid, entry, Map.new(opts))
  end

  defp build_update_attrs(pid, entry, %{} = opts) do
    with {:ok, title} <- validate_title(Map.get(opts, :title, entry.title)),
         {:ok, content} <- fetch_or_read_content(pid, opts),
         {:ok, decorations} <- fetch_or_preserve_decorations(pid, opts) do
      {:ok,
       %{
         title: title,
         content: content,
         decorations: decorations,
         cursor: Map.get(opts, :cursor),
         meta: Map.get(opts, :meta, entry.meta),
         filetype: Map.get(opts, :filetype),
         filename_hint: Map.get(opts, :filename_hint)
       }}
    end
  end

  @spec fetch_or_read_content(pid(), map()) ::
          {:ok, String.t()} | {:error, :closed_buffer | {:invalid_content, term()}}
  defp fetch_or_read_content(_pid, %{content: content}) when is_binary(content),
    do: {:ok, content}

  defp fetch_or_read_content(_pid, %{content: bad}),
    do: {:error, {:invalid_content, bad}}

  defp fetch_or_read_content(pid, _opts) do
    {:ok, Buffer.content(pid)}
  catch
    :exit, _reason -> {:error, :closed_buffer}
  end

  @spec validate_title(term()) :: {:ok, String.t()} | {:error, {:invalid_title, term()}}
  defp validate_title(title) when is_binary(title), do: {:ok, title}
  defp validate_title(invalid), do: {:error, {:invalid_title, invalid}}

  @spec validate_content(term()) :: {:ok, String.t()} | {:error, {:invalid_content, term()}}
  defp validate_content(content) when is_binary(content), do: {:ok, content}
  defp validate_content(invalid), do: {:error, {:invalid_content, invalid}}

  @spec fetch_or_preserve_decorations(pid(), map()) ::
          {:ok, term()} | {:error, :closed_buffer}
  defp fetch_or_preserve_decorations(_pid, %{decorations: decorations}), do: {:ok, decorations}

  defp fetch_or_preserve_decorations(pid, _opts) do
    {:ok, {:preserve, Buffer.decorations(pid)}}
  catch
    :exit, _reason -> {:error, :closed_buffer}
  end

  @spec validate_cursor(term()) ::
          {:ok, Spec.cursor() | nil} | {:error, {:invalid_cursor, term()}}
  defp validate_cursor(nil), do: {:ok, nil}

  defp validate_cursor({line, col} = cursor)
       when is_integer(line) and line >= 0 and is_integer(col) and col >= 0,
       do: {:ok, cursor}

  defp validate_cursor(invalid), do: {:error, {:invalid_cursor, invalid}}

  @spec resolve_update_cursor(pid(), term()) ::
          {:ok, Spec.cursor()} | {:error, :closed_buffer | {:invalid_cursor, term()}}
  defp resolve_update_cursor(pid, nil) do
    {:ok, Buffer.cursor(pid)}
  catch
    :exit, _reason -> {:error, :closed_buffer}
  end

  defp resolve_update_cursor(_pid, cursor), do: validate_cursor(cursor)

  @spec resolve_owned(EditorState.t(), source(), pid() | term()) ::
          {:ok, pid(), VirtualBuffers.entry()} | {:error, :not_found}
  defp resolve_owned(state, source, pid) when is_pid(pid) do
    case BufferLifecycle.get_owned_virtual_buffer(state.buffer_lifecycle, source, pid) do
      {:ok, entry} -> {:ok, pid, entry}
      :error -> {:error, :not_found}
    end
  end

  defp resolve_owned(state, source, key) do
    case BufferLifecycle.find_virtual_buffer(state.buffer_lifecycle, source, key) do
      nil -> {:error, :not_found}
      pid -> resolve_owned(state, source, pid)
    end
  end

  @spec resolve_filetype(atom() | nil, String.t() | nil) :: atom()
  defp resolve_filetype(filetype, _hint) when is_atom(filetype) and not is_nil(filetype),
    do: filetype

  defp resolve_filetype(nil, hint) when is_binary(hint), do: Language.detect_filetype(hint)
  defp resolve_filetype(_filetype, _hint), do: :text

  @spec current_extension_source() :: {:ok, source()} | {:error, :source_unavailable}
  defp current_extension_source do
    case InvocationContext.current_source() do
      {:ok, {:extension, _name} = source} -> {:ok, source}
      _other -> {:error, :source_unavailable}
    end
  end

  @spec stop_buffer(pid()) :: :ok
  defp stop_buffer(buffer) do
    GenServer.stop(buffer, :normal)
  catch
    :exit, reason when reason in [:noproc, :normal, :shutdown] -> :ok
    :exit, {reason, _call} when reason in [:noproc, :normal, :shutdown] -> :ok
  end
end
